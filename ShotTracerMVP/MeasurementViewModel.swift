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
    static let supportedClubs: [String] = ["Driver", "3W", "5W", "7I", "9I", "PW", "SW"]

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

    private static let captureQualityPresetKey = "camera.captureQualityPreset"

    @Published var hintText: String = "カメラをボールに向けてください"
    @Published var phase: TrackingPhase = .idle
    @Published var metrics = ShotMetrics()
    @Published var tracerPointsNormalized: [CGPoint] = []
    @Published var isTapEnabled: Bool = true
    @Published var aimPointNormalized: CGPoint? = nil
    @Published var selectedClub: String = "Driver"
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
    
    @Published var isRecording: Bool = false
    @Published var videoThumbnail: UIImage? = nil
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
    private let recoveryDirectoryURL: URL?
    private let photoLibrarySaver: (URL, @escaping (Bool, String?) -> Void) -> Void
    struct ImpactBurstGate {
        private(set) var burstUntil: CMTime = .invalid
        private(set) var canTriggerOriginBurst: Bool = true
        private(set) var canTriggerTrackerBurst: Bool = false
        private var originStableFrames: Int = 0
        private var trackerStableFrames: Int = 0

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

            if originColorDiff < 0.007 {
                originStableFrames += 1
                if originStableFrames >= 2 {
                    canTriggerOriginBurst = true
                }
            } else {
                originStableFrames = 0
            }

            if hasTrackerColorSample && trackerColorDiff < 0.025 {
                trackerStableFrames += 1
                if trackerStableFrames >= 4 {
                    canTriggerTrackerBurst = true
                }
            } else {
                trackerStableFrames = 0
            }

            let shouldTriggerOrigin =
                canTriggerOriginBurst && originColorDiff >= 0.010
            let shouldTriggerTracker =
                canTriggerTrackerBurst &&
                hasTrackerColorSample &&
                trackerColorDiff >= 0.08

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

    private struct TimedTrackedPoint {
        let point: CGPoint
        let presentationTime: CMTime
    }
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
    }

    nonisolated struct BallisticSimulationResult {
        let trajectoryPoints: [CGPoint]
        let metrics: ShotMetrics
        let hangTimeSeconds: Double
    }

    private struct ClubCalibrationSpec {
        let baseSpeed: Double
        let minSpeed: Double
        let maxSpeed: Double
        let baseLaunchDeg: Double
        let minLaunchDeg: Double
        let maxLaunchDeg: Double
        let spinRPM: Double
        let baseCd: Double
    }

    private struct LumaFrame {
        let width: Int
        let height: Int
        let values: [UInt8]
    }

    nonisolated struct BallCoreGrid {
        static let size: Int = 44
        let rgb: [UInt8] // length = size * size * 3

        func pixel(x: Int, y: Int) -> (r: Float, g: Float, b: Float, luma: Float) {
            let idx = (y * Self.size + x) * 3
            let r = Float(rgb[idx])
            let g = Float(rgb[idx + 1])
            let b = Float(rgb[idx + 2])
            let luma = 0.299 * r + 0.587 * g + 0.114 * b
            return (r, g, b, luma)
        }
    }

    nonisolated struct BallCoreEvaluation {
        let minCoreDiff: Float
        let trimmedRingDiff: Float
        let coreGoneThreshold: Float
        let isCoreMissingNow: Bool
        let isBackgroundStationary: Bool
        let didJustVanish: Bool
        let consecutiveMissingStationaryFrames: Int
        let isConfirmedDisappearance: Bool
    }

    nonisolated struct BallCoreMonitor {
        private(set) var isInitialized: Bool = false
        private(set) var coreCenterX: Int = 22
        private(set) var coreCenterY: Int = 22
        private(set) var initialBallContrast: Float = 0.20
        private var initialGrid: BallCoreGrid?
        private var cleanRingGrid: BallCoreGrid?
        private var baselineCoreDiff: Float = 0.008
        private(set) var stablePresentFrames: Int = 0
        private var wasMissingPrevFrame: Bool = false
        private(set) var consecutiveMissingFrames: Int = 0
        private(set) var consecutiveMissingStationaryFrames: Int = 0
        private var transientRingTransitAllowance: Int = 0
        private(set) var lastIntactPts: CMTime = .invalid

        mutating func evaluate(
            grid: BallCoreGrid,
            at presentationTime: CMTime
        ) -> BallCoreEvaluation {
            let n = BallCoreGrid.size
            if !isInitialized {
                var bestCX = n / 2
                var bestCY = n / 2
                var bestScore: Float = -Float.infinity
                var bestContrast: Float = 0.15

                for cy in 12...(n - 13) {
                    for cx in 12...(n - 13) {
                        let dist = hypot(Float(cx - n / 2), Float(cy - n / 2))
                        guard dist <= 11.0 else { continue }

                        var cR: Float = 0, cG: Float = 0, cB: Float = 0, cL: Float = 0
                        var cCount: Float = 0
                        for dy in -3...3 {
                            for dx in -3...3 {
                                let px = grid.pixel(x: cx + dx, y: cy + dy)
                                cR += px.r; cG += px.g; cB += px.b; cL += px.luma
                                cCount += 1
                            }
                        }
                        cR /= cCount; cG /= cCount; cB /= cCount; cL /= cCount

                        var rR: Float = 0, rG: Float = 0, rB: Float = 0, rL: Float = 0
                        var rCount: Float = 0
                        for dy in -8...8 {
                            for dx in -8...8 {
                                let cheb = max(abs(dx), abs(dy))
                                guard cheb >= 6 && cheb <= 8 else { continue }
                                let px = grid.pixel(x: cx + dx, y: cy + dy)
                                rR += px.r; rG += px.g; rB += px.b; rL += px.luma
                                rCount += 1
                            }
                        }
                        rR /= max(rCount, 1); rG /= max(rCount, 1); rB /= max(rCount, 1); rL /= max(rCount, 1)

                        let colorDiff = (abs(cR - rR) + abs(cG - rG) + abs(cB - rB)) / 3.0
                        let brightDiff = max(0.0, cL - rL)
                        let score = colorDiff + brightDiff * 0.65 - dist * 1.4
                        if score > bestScore {
                            bestScore = score
                            bestCX = cx
                            bestCY = cy
                            bestContrast = max(0.08, (colorDiff + brightDiff * 0.5) / 255.0)
                        }
                    }
                }

                coreCenterX = bestCX
                coreCenterY = bestCY
                initialBallContrast = bestContrast
                initialGrid = grid
                cleanRingGrid = grid
                isInitialized = true
                stablePresentFrames = 1
                lastIntactPts = presentationTime
                return BallCoreEvaluation(
                    minCoreDiff: 0.0,
                    trimmedRingDiff: 0.0,
                    coreGoneThreshold: max(0.042, min(0.095, bestContrast * 0.22)),
                    isCoreMissingNow: false,
                    isBackgroundStationary: true,
                    didJustVanish: false,
                    consecutiveMissingStationaryFrames: 0,
                    isConfirmedDisappearance: false
                )
            }

            guard let initGrid = initialGrid, let ringRef = cleanRingGrid else {
                return BallCoreEvaluation(
                    minCoreDiff: 0.0,
                    trimmedRingDiff: 0.0,
                    coreGoneThreshold: 0.06,
                    isCoreMissingNow: false,
                    isBackgroundStationary: true,
                    didJustVanish: false,
                    consecutiveMissingStationaryFrames: 0,
                    isConfirmedDisappearance: false
                )
            }

            // 1. ±4セル（カメラ微振動許容）での 7x7 ボールコアテンプレート最小SAD
            var minCoreDiff: Float = Float.infinity
            for shiftY in -4...4 {
                let targetCY = coreCenterY + shiftY
                guard targetCY - 3 >= 0 && targetCY + 3 < n else { continue }
                for shiftX in -4...4 {
                    let targetCX = coreCenterX + shiftX
                    guard targetCX - 3 >= 0 && targetCX + 3 < n else { continue }
                    var sadSum: Float = 0.0
                    for uY in -3...3 {
                        for uX in -3...3 {
                            let curPx = grid.pixel(x: targetCX + uX, y: targetCY + uY)
                            let refPx = initGrid.pixel(x: coreCenterX + uX, y: coreCenterY + uY)
                            sadSum += abs(curPx.r - refPx.r) + abs(curPx.g - refPx.g) + abs(curPx.b - refPx.b)
                        }
                    }
                    let sad = sadSum / (49.0 * 765.0)
                    if sad < minCoreDiff {
                        minCoreDiff = sad
                    }
                }
            }

            // 2. 外周リング（ボール中心から距離14セル以上）の下位60%トリム平均差分
            // アドレス時のクラブヘッド侵入や打撃後のティー飛散（一部の変化）に影響されず、カメラパン・遮蔽のみを検知
            var ringDiffs: [Float] = []
            ringDiffs.reserveCapacity(800)
            for y in stride(from: 0, to: n, by: 2) {
                for x in stride(from: 0, to: n, by: 2) {
                    let cheb = max(abs(x - coreCenterX), abs(y - coreCenterY))
                    guard cheb >= 14 else { continue }
                    let curPx = grid.pixel(x: x, y: y)
                    let r1 = ringRef.pixel(x: x, y: y)
                    let r0 = initGrid.pixel(x: x, y: y)
                    let d1 = (abs(curPx.r - r1.r) + abs(curPx.g - r1.g) + abs(curPx.b - r1.b)) / 765.0
                    let d0 = (abs(curPx.r - r0.r) + abs(curPx.g - r0.g) + abs(curPx.b - r0.b)) / 765.0
                    ringDiffs.append(min(d1, d0))
                }
            }
            ringDiffs.sort()
            let trimCount = max(1, Int(Float(ringDiffs.count) * 0.60))
            var ringSum: Float = 0.0
            for i in 0..<trimCount { ringSum += ringDiffs[i] }
            let trimmedRingDiff = ringSum / Float(trimCount)

            let coreGoneThreshold = max(
                0.042,
                min(0.095, max(baselineCoreDiff * 3.2, initialBallContrast * 0.22))
            )

            let isCoreIntact = minCoreDiff < coreGoneThreshold * 0.78
            if isCoreIntact {
                baselineCoreDiff = min(0.025, max(0.005, baselineCoreDiff * 0.85 + minCoreDiff * 0.15))
                stablePresentFrames += 1
                lastIntactPts = presentationTime
                if trimmedRingDiff < 0.022 && stablePresentFrames.isMultiple(of: 8) {
                    cleanRingGrid = grid
                }
            }

            let isCoreMissingNow = (stablePresentFrames >= 5) && (minCoreDiff >= coreGoneThreshold)
            let isBackgroundStationary =
                trimmedRingDiff < 0.048 &&
                minCoreDiff >= max(trimmedRingDiff * 1.75, coreGoneThreshold)

            let didJustVanish = isCoreMissingNow && !wasMissingPrevFrame
            wasMissingPrevFrame = isCoreMissingNow

            if isCoreMissingNow {
                consecutiveMissingFrames += 1
                if isBackgroundStationary {
                    consecutiveMissingStationaryFrames += 1
                    transientRingTransitAllowance = 1
                } else if consecutiveMissingFrames <= 2 || transientRingTransitAllowance > 0 {
                    // インパクト直後1〜2フレームのクラブヘッド通過中はリセットせず待機
                    transientRingTransitAllowance = max(0, transientRingTransitAllowance - 1)
                } else {
                    // カメラが大きく動いた／人が前を横切った場合は誤発火防止のためリセット
                    consecutiveMissingStationaryFrames = 0
                }
            } else {
                consecutiveMissingFrames = 0
                consecutiveMissingStationaryFrames = 0
                transientRingTransitAllowance = 0
            }

            let isConfirmedDisappearance = consecutiveMissingStationaryFrames >= 6

            return BallCoreEvaluation(
                minCoreDiff: minCoreDiff,
                trimmedRingDiff: trimmedRingDiff,
                coreGoneThreshold: coreGoneThreshold,
                isCoreMissingNow: isCoreMissingNow,
                isBackgroundStationary: isBackgroundStationary,
                didJustVanish: didJustVanish,
                consecutiveMissingStationaryFrames: consecutiveMissingStationaryFrames,
                isConfirmedDisappearance: isConfirmedDisappearance
            )
        }
    }

    private struct CoreMLFlightDetection {
        let candidate: (box: CGRect, confidence: VNConfidence)?
        let diagnostics: [String]
    }

    let camera = CameraManager()
    @Published private(set) var isVideoMode: Bool = false
    private var currentVideoURL: URL?
    private var activeExportVideoURLs: Set<URL> = []
    private var videoAnalysisTask: Task<Void, Never>?

    // B1 & B2: 共有Core MLモデルから生成したVNCoreMLRequestを再利用
    private lazy var flightCoreMLRequest: VNCoreMLRequest? = {
        GolfBallDetectorService.shared.makeReusableRequest()
    }()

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
    }

    deinit {
        tracerRevealCompletionTask?.cancel()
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
                if phase == .idle && hintText.contains("許可") {
                    hintText = "ボールをタップ、またはAuto Modeを開始"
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
                    hintText = "動画内のボールをタップして解析開始"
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
            hintText = "対象の動画ファイルが見つかりません"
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
                    self.hintText = "退避した動画をカメラロールに再保存しました！"
                    completion?(true)
                } else {
                    self.refreshRecoveredVideos()
                    let base = failureMessage ?? "再保存に失敗しました"
                    self.hintText = "\(base)（動画はアプリ内に保持されています）"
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

    private nonisolated static func clubCalibrationSpec(
        for club: String
    ) -> ClubCalibrationSpec {
        switch club {
        case "Driver":
            return ClubCalibrationSpec(
                baseSpeed: 64.0,
                minSpeed: 48.0,
                maxSpeed: 76.0,
                baseLaunchDeg: 12.5,
                minLaunchDeg: 8.5,
                maxLaunchDeg: 18.0,
                spinRPM: 2500.0,
                baseCd: 0.212
            )
        case "3W":
            return ClubCalibrationSpec(
                baseSpeed: 60.0,
                minSpeed: 45.0,
                maxSpeed: 71.0,
                baseLaunchDeg: 13.5,
                minLaunchDeg: 9.5,
                maxLaunchDeg: 19.5,
                spinRPM: 3400.0,
                baseCd: 0.218
            )
        case "5W":
            return ClubCalibrationSpec(
                baseSpeed: 57.0,
                minSpeed: 42.0,
                maxSpeed: 67.0,
                baseLaunchDeg: 15.0,
                minLaunchDeg: 11.0,
                maxLaunchDeg: 21.5,
                spinRPM: 4200.0,
                baseCd: 0.224
            )
        case "7I":
            return ClubCalibrationSpec(
                baseSpeed: 49.0,
                minSpeed: 35.0,
                maxSpeed: 59.0,
                baseLaunchDeg: 18.5,
                minLaunchDeg: 13.5,
                maxLaunchDeg: 24.5,
                spinRPM: 6200.0,
                baseCd: 0.235
            )
        case "9I":
            return ClubCalibrationSpec(
                baseSpeed: 43.5,
                minSpeed: 30.0,
                maxSpeed: 53.0,
                baseLaunchDeg: 22.5,
                minLaunchDeg: 17.0,
                maxLaunchDeg: 28.5,
                spinRPM: 7800.0,
                baseCd: 0.245
            )
        case "PW":
            return ClubCalibrationSpec(
                baseSpeed: 39.0,
                minSpeed: 24.0,
                maxSpeed: 48.0,
                baseLaunchDeg: 25.5,
                minLaunchDeg: 19.5,
                maxLaunchDeg: 32.0,
                spinRPM: 8800.0,
                baseCd: 0.255
            )
        case "SW":
            return ClubCalibrationSpec(
                baseSpeed: 33.0,
                minSpeed: 16.0,
                maxSpeed: 42.0,
                baseLaunchDeg: 29.0,
                minLaunchDeg: 22.0,
                maxLaunchDeg: 36.0,
                spinRPM: 9500.0,
                baseCd: 0.265
            )
        default:
            return ClubCalibrationSpec(
                baseSpeed: 49.0,
                minSpeed: 35.0,
                maxSpeed: 59.0,
                baseLaunchDeg: 18.5,
                minLaunchDeg: 13.5,
                maxLaunchDeg: 24.5,
                spinRPM: 6200.0,
                baseCd: 0.235
            )
        }
    }

    nonisolated static func simulate3DLaserTrajectory(
        _ input: BallisticSimulationInput
    ) -> BallisticSimulationResult {
        guard let firstPt = input.measuredPoints.first else {
            return BallisticSimulationResult(
                trajectoryPoints: [],
                metrics: ShotMetrics(),
                hangTimeSeconds: 0.0
            )
        }

        guard input.measuredPoints.count >= 2,
              let lastPt = input.measuredPoints.last else {
            let fallback = [
                firstPt,
                CGPoint(x: firstPt.x, y: max(0.0, firstPt.y - 0.02))
            ]
            return BallisticSimulationResult(
                trajectoryPoints: fallback,
                metrics: ShotMetrics(),
                hangTimeSeconds: 1.0
            )
        }

        let dtMeasured = max(1.0 / 240.0, min(0.50, input.measuredDurationSeconds))
        let rawVx = Double(lastPt.x - firstPt.x) / dtMeasured
        let rawVy = Double(firstPt.y - lastPt.y) / dtMeasured

        // 1. カメラ実画角（FOV）＆ズーム倍率に基づく視角速度キャリブレーション
        let fovDeg = min(110.0, max(35.0, input.horizontalFOVDegrees))
        let zoom = max(1.0, Double(input.zoomScale))
        let tanHalfLong = tan((fovDeg * .pi / 180.0) / 2.0) / zoom
        let tanHalfX = input.isPortraitSpace ? (tanHalfLong * 9.0 / 16.0) : tanHalfLong
        let tanHalfY = input.isPortraitSpace ? tanHalfLong : (tanHalfLong * 9.0 / 16.0)

        let omegaX = min(1.6, max(-1.6, rawVx * 2.0 * tanHalfX))
        let omegaY = min(1.8, max(0.08, rawVy * 2.0 * tanHalfY))
        let omegaMag = hypot(omegaX, omegaY)

        // 2. 番手プロファイル × 視角速度による初期3D弾道条件の推定
        let spec = clubCalibrationSpec(for: input.club)
        let speedFactor = min(1.20, max(0.70, 0.72 + 0.28 * (omegaMag / 0.68)))
        let ballSpeedMS = min(spec.maxSpeed, max(spec.minSpeed, spec.baseSpeed * speedFactor))

        let launchDeltaDeg = min(6.0, max(-5.0, (omegaY - 0.68) * 9.0))
        let launchDeg = min(spec.maxLaunchDeg, max(spec.minLaunchDeg, spec.baseLaunchDeg + launchDeltaDeg))
        let launchRad = launchDeg * .pi / 180.0

        let azimuthRad = min(
            14.0 * .pi / 180.0,
            max(-14.0 * .pi / 180.0, atan2(omegaX, max(omegaY, 0.08)) * 0.35)
        )
        let directionDeg = azimuthRad * 180.0 / .pi
        let spinTilt = min(
            12.0 * .pi / 180.0,
            max(-12.0 * .pi / 180.0, azimuthRad * 0.45)
        )

        // 3. 公認ゴルフボール3D空力シミュレーション（重力 + 空気抵抗 + マグヌス揚力）
        let g = 9.80665
        let rho = 1.204
        let mass = 0.04593
        let radius = 0.021335
        let area = Double.pi * radius * radius
        let aeroConst = 0.5 * rho * area / mass
        let omegaSpin0 = spec.spinRPM * 2.0 * .pi / 60.0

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
            let omegaSpin = omegaSpin0 * exp(-t / 14.0)
            let spinRatio = (radius * omegaSpin) / max(v, 1.0)

            let cl = min(0.33, 0.065 + (0.40 * spinRatio) / (0.22 + spinRatio))
            let cd = spec.baseCd + 0.12 * spinRatio * spinRatio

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
        let carryYards = max(5.0, min(340.0, carryMeters * 1.09361))
        let apexFeet = max(1.0, min(190.0, maxY3D * 3.28084))
        let hangTimeSeconds = min(6.5, max(1.2, landState.t))

        // 4. 3Dピンホール透視投影によるレーザー弾道 2D 正規化スクリーン射影
        // 後方ダウンザライン視点の実効奥行き圧縮 W = 1 + ΔZ / Dp (Dp = 13.5m) により、
        // 打ち出し直後は一直線のレーザーとして伸び、最高到達点で鋭くヘアピン状に折り返し、
        // 遠方フェアウェイへほぼ垂直に急降下するツアー中継シルエットを形成する。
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

        let normApex = min(1.30, max(0.28, maxY3D / 26.0))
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

            // g_k は τ=0 と着弾点の両方で 0 となり、上昇中は Dp による透視圧縮を受けた高さを表す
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
            apexFeet: apexFeet
        )

        return BallisticSimulationResult(
            trajectoryPoints: predictedPoints,
            metrics: resultMetrics,
            hangTimeSeconds: hangTimeSeconds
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

        hintText = isVideoMode
            ? "動画内のボールをタップしてください"
            : "ボールをタップ、またはAuto Modeを開始"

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

    func armTracking(atPixelPoint point: CGPoint, in containerSize: CGSize = .zero) {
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
            DispatchQueue.main.async { [weak self] in
                guard let self = self, let normPoint = self.aimPointNormalized else { return }
                self.lockedBallCenter = normPoint
                let boxWidth: CGFloat = 0.05
                let boxHeight: CGFloat = 0.05

                self.debugBoundingBoxNormalized = CGRect(
                    x: normPoint.x - boxWidth / 2,
                    y: normPoint.y - boxHeight / 2,
                    width: boxWidth,
                    height: boxHeight
                )
                self.phase = .armed
                self.hintText = "動画を解析中..."
                if let url = self.currentVideoURL { self.runVideoAnalysisLoop(at: url) }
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
            self.hintText = self.isContinuousAutoMode
                ? "位置を補正しました（連続モード継続）"
                : "準備完了（手動ロック）"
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
        self.hintText = "点線の枠内にボールを置いてください"
        camera.startAutoDetection(atNormalizedViewPoint: autoSearchPoint)
    }

    func returnToLiveCamera() {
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
        hintText = "前のショットを保存中です。次のボールをお待ちください"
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
        hintText = "次のボールを探しています"
        camera.startAutoDetection(atNormalizedViewPoint: autoSearchPoint)
    }
    
    func setZoom(scale: CGFloat) {
        self.currentZoomScale = scale
        camera.setZoom(scale: scale)
    }

    func stopMeasurement() {
        finishTracerRevealImmediately()
        videoAnalysisTask?.cancel()
        videoAnalysisTask = nil
        armedRecordingURL = nil
        camera.stopTracking()
        camera.stop()
    }

    func forceEndAndSave() {
        guard phase == .shotTracking else { return }
        isContinuousAutoMode = false
        isWaitingToSearchForNextBall = false
        armedRecordingURL = nil
        self.runBallisticSimulation()
        self.onShotCompleted?()
        let savedPoints = self.tracerPointsNormalized
        self.phase = .idle
        self.hintText = "計測完了（手動）：弾道を予測保存します"
        
        if isVideoMode, let rawURL = currentVideoURL {
            exportImportedVideo(rawURL: rawURL)
        } else {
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

    func prepareVideoAnalysis(at url: URL) {
        videoAnalysisTask?.cancel()
        removeCurrentImportedVideo()
        self.currentVideoURL = url
        self.isContinuousAutoMode = false
        self.isWaitingToSearchForNextBall = false
        self.isVideoMode = true
        self.camera.stop()
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        // B6: 4K動画のフル解像度サムネイル展開によるメモリ急増を防ぐ
        generator.maximumSize = CGSize(width: 1920, height: 1920)
        let time = CMTime(seconds: 0.1, preferredTimescale: 600)
        generator.generateCGImagesAsynchronously(forTimes: [NSValue(time: time)]) { [weak self] _, cgImage, _, result, error in
            if let error = error {
                AppLogger.error("Thumbnail Generation Error: \(error)", category: .export)
                return
            }
            guard let cgImage = cgImage, result == .succeeded else { return }
            let uiImage = UIImage(cgImage: cgImage)
            DispatchQueue.main.async {
                guard let self, self.currentVideoURL == url else { return }
                self.videoThumbnail = uiImage
                self.resetTracer()
                self.hintText = "動画内のボールをタップして解析開始"
                self.isTapEnabled = true
            }
        }
    }

    func handleVideoImportFailure(_ message: String) {
        hintText = message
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
        let lenU = hypot(transform.a, transform.b)
        let lenV = hypot(transform.c, transform.d)
        guard lenU > 0, lenV > 0 else { return .up }

        let ux = Int((transform.a / lenU).rounded())
        let uy = Int((transform.b / lenU).rounded())
        let vx = Int((transform.c / lenV).rounded())
        let vy = Int((transform.d / lenV).rounded())

        switch (ux, uy, vx, vy) {
        case (1, 0, 0, 1):
            return .up
        case (-1, 0, 0, -1):
            return .down
        case (0, 1, -1, 0):
            return .right
        case (0, -1, 1, 0):
            return .left
        case (-1, 0, 0, 1):
            return .upMirrored
        case (1, 0, 0, -1):
            return .downMirrored
        case (0, 1, 1, 0):
            return .leftMirrored
        case (0, -1, -1, 0):
            return .rightMirrored
        default:
            return .up
        }
    }

    nonisolated static func rawBufferPoint(
        fromVisionPoint visionPoint: CGPoint,
        orientation: CGImagePropertyOrientation
    ) -> CGPoint {
        let dx = visionPoint.x
        let dy = 1.0 - visionPoint.y

        switch orientation {
        case .up:
            return CGPoint(x: dx, y: dy)
        case .down:
            return CGPoint(x: 1.0 - dx, y: 1.0 - dy)
        case .right:
            return CGPoint(x: dy, y: 1.0 - dx)
        case .left:
            return CGPoint(x: 1.0 - dy, y: dx)
        case .upMirrored:
            return CGPoint(x: 1.0 - dx, y: dy)
        case .downMirrored:
            return CGPoint(x: dx, y: 1.0 - dy)
        case .leftMirrored:
            return CGPoint(x: dy, y: dx)
        case .rightMirrored:
            return CGPoint(x: 1.0 - dy, y: 1.0 - dx)
        }
    }

    private func getAverageColor(
        from pixelBuffer: CVPixelBuffer,
        in rectNormalized: CGRect,
        orientation: CGImagePropertyOrientation = .up
    ) -> (r: Float, g: Float, b: Float)? {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let heightReal = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)

        let corner1 = Self.rawBufferPoint(
            fromVisionPoint: CGPoint(x: rectNormalized.minX, y: rectNormalized.minY),
            orientation: orientation
        )
        let corner2 = Self.rawBufferPoint(
            fromVisionPoint: CGPoint(x: rectNormalized.maxX, y: rectNormalized.maxY),
            orientation: orientation
        )
        let minRawX = min(corner1.x, corner2.x)
        let maxRawX = max(corner1.x, corner2.x)
        let minRawY = min(corner1.y, corner2.y)
        let maxRawY = max(corner1.y, corner2.y)

        let startX = max(0, Int(minRawX * CGFloat(width)))
        let startY = max(0, Int(minRawY * CGFloat(heightReal)))
        let endX = min(width - 1, Int(maxRawX * CGFloat(width)))
        let endY = min(heightReal - 1, Int(maxRawY * CGFloat(heightReal)))

        guard startX < endX && startY < endY else { return nil }
        var sumR: Int = 0, sumG: Int = 0, sumB: Int = 0, count: Int = 0

        for y in startY...endY {
            let rowData = baseAddress.advanced(by: y * bytesPerRow)
            for x in startX...endX {
                let offset = x * 4
                sumB += Int(rowData.load(fromByteOffset: offset, as: UInt8.self))
                sumG += Int(rowData.load(fromByteOffset: offset + 1, as: UInt8.self))
                sumR += Int(rowData.load(fromByteOffset: offset + 2, as: UInt8.self))
                count += 1
            }
        }
        guard count > 0 else { return nil }
        return (Float(sumR) / Float(count), Float(sumG) / Float(count), Float(sumB) / Float(count))
    }

    private func calculateColorDifference(color1: (r: Float, g: Float, b: Float), color2: (r: Float, g: Float, b: Float)) -> Float {
        let diffR = abs(color1.r - color2.r)
        let diffG = abs(color1.g - color2.g)
        let diffB = abs(color1.b - color2.b)
        return (diffR + diffG + diffB) / (255.0 * 3.0)
    }

    private func makeBallCoreGrid(
        from pixelBuffer: CVPixelBuffer,
        in visionRect: CGRect,
        orientation: CGImagePropertyOrientation = .up
    ) -> BallCoreGrid? {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let imageWidth = CVPixelBufferGetWidth(pixelBuffer)
        let imageHeight = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let clampedRect = visionRect.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard clampedRect.width > 0.005, clampedRect.height > 0.005 else { return nil }

        let n = BallCoreGrid.size
        var rgb = [UInt8](repeating: 0, count: n * n * 3)

        for y in 0..<n {
            let visionY = clampedRect.maxY - (CGFloat(y) + 0.5) / CGFloat(n) * clampedRect.height
            for x in 0..<n {
                let visionX = clampedRect.minX + (CGFloat(x) + 0.5) / CGFloat(n) * clampedRect.width
                let rawPt = Self.rawBufferPoint(
                    fromVisionPoint: CGPoint(x: visionX, y: visionY),
                    orientation: orientation
                )
                let sx = min(imageWidth - 1, max(0, Int(rawPt.x * CGFloat(imageWidth))))
                let sy = min(imageHeight - 1, max(0, Int(rawPt.y * CGFloat(imageHeight))))
                let row = baseAddress.advanced(by: sy * bytesPerRow)
                let offset = sx * 4
                let dst = (y * n + x) * 3
                rgb[dst] = row.load(fromByteOffset: offset + 2, as: UInt8.self)     // R
                rgb[dst + 1] = row.load(fromByteOffset: offset + 1, as: UInt8.self) // G
                rgb[dst + 2] = row.load(fromByteOffset: offset, as: UInt8.self)     // B
            }
        }
        return BallCoreGrid(rgb: rgb)
    }

    private func detectFlightBall(
        in pixelBuffer: CVPixelBuffer,
        orientation: CGImagePropertyOrientation = .up,
        searchBox: CGRect
    ) -> CoreMLFlightDetection {
        guard let request = flightCoreMLRequest else {
            return CoreMLFlightDetection(
                candidate: nil,
                diagnostics: ["🤖 CORE ML REJECTED reason:model-unavailable"]
            )
        }

        do {
            try VNImageRequestHandler(
                cvPixelBuffer: pixelBuffer,
                orientation: orientation
            ).perform([request])
        } catch {
            AppLogger.error("❌ Core ML request failed: \(error)", category: .vision)
            return CoreMLFlightDetection(
                candidate: nil,
                diagnostics: ["🤖 CORE ML REJECTED reason:request-failed"]
            )
        }

        let acceptedSearchBox = searchBox
            .insetBy(dx: -0.02, dy: -0.02)
            .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))

        let observations =
            request.results as? [VNRecognizedObjectObservation] ?? []
        var diagnostics: [String] = []
        var candidates: [(box: CGRect, confidence: VNConfidence)] = []

        if observations.isEmpty {
            diagnostics.append("🤖 CORE ML RAW no-object-observations")
        }

        for observation in observations {
            let labels = observation.labels.map {
                "\($0.identifier):\(String(format: "%.3f", $0.confidence))"
            }.joined(separator: ",")
            let box = observation.boundingBox
            let normalizedLabel = observation.labels.first?.identifier
                .lowercased()
                .replacingOccurrences(of: " ", with: "_")
                .replacingOccurrences(of: "-", with: "_")
            let golfBallLabel = observation.labels.first(where: {
                $0.identifier.lowercased()
                    .replacingOccurrences(of: " ", with: "_")
                    .replacingOccurrences(of: "-", with: "_") == "golf_ball"
            })

            guard let golfBallLabel else {
                diagnostics.append(
                    "🤖 CORE ML REJECTED reason:label-mismatch " +
                    "labels:[\(labels)] primary:\(normalizedLabel ?? "none")"
                )
                continue
            }

            guard golfBallLabel.confidence >= 0.25 else {
                diagnostics.append(
                    "🤖 CORE ML REJECTED reason:low-confidence " +
                    "label:\(golfBallLabel.identifier) " +
                    "confidence:\(golfBallLabel.confidence)"
                )
                continue
            }

            guard acceptedSearchBox.contains(
                CGPoint(x: box.midX, y: box.midY)
            ) else {
                diagnostics.append(
                    "🤖 CORE ML REJECTED reason:outside-search-box " +
                    "label:\(golfBallLabel.identifier) " +
                    "confidence:\(golfBallLabel.confidence) " +
                    "x:\(box.midX) y:\(box.midY)"
                )
                continue
            }

            diagnostics.append(
                "🤖 CORE ML RAW label:\(golfBallLabel.identifier) " +
                "confidence:\(golfBallLabel.confidence) " +
                "x:\(box.midX) y:\(box.midY) " +
                "w:\(box.width) h:\(box.height)"
            )
            candidates.append((box, golfBallLabel.confidence))
        }

        return CoreMLFlightDetection(
            candidate: candidates.max { $0.confidence < $1.confidence },
            diagnostics: diagnostics
        )
    }

    private func makeLumaFrame(
        from pixelBuffer: CVPixelBuffer,
        in rectNormalized: CGRect,
        orientation: CGImagePropertyOrientation = .up,
        width: Int = 96,
        height: Int = 128
    ) -> LumaFrame? {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            return nil
        }

        let imageWidth = CVPixelBufferGetWidth(pixelBuffer)
        let imageHeight = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let searchRect = rectNormalized.intersection(
            CGRect(x: 0, y: 0, width: 1, height: 1)
        )

        guard searchRect.width > 0, searchRect.height > 0 else {
            return nil
        }

        var values = [UInt8](repeating: 0, count: width * height)

        for y in 0..<height {
            let visionY =
                searchRect.maxY -
                (CGFloat(y) + 0.5) / CGFloat(height) * searchRect.height

            for x in 0..<width {
                let visionX =
                    searchRect.minX +
                    (CGFloat(x) + 0.5) / CGFloat(width) * searchRect.width
                let rawPoint = Self.rawBufferPoint(
                    fromVisionPoint: CGPoint(x: visionX, y: visionY),
                    orientation: orientation
                )
                let sourceX = min(
                    imageWidth - 1,
                    max(0, Int(rawPoint.x * CGFloat(imageWidth)))
                )
                let sourceY = min(
                    imageHeight - 1,
                    max(0, Int(rawPoint.y * CGFloat(imageHeight)))
                )
                let row = baseAddress.advanced(by: sourceY * bytesPerRow)
                let offset = sourceX * 4
                let blue = Int(row.load(fromByteOffset: offset, as: UInt8.self))
                let green = Int(
                    row.load(fromByteOffset: offset + 1, as: UInt8.self)
                )
                let red = Int(
                    row.load(fromByteOffset: offset + 2, as: UInt8.self)
                )
                values[y * width + x] = UInt8(
                    (77 * red + 150 * green + 29 * blue) >> 8
                )
            }
        }

        return LumaFrame(width: width, height: height, values: values)
    }

    private func movingBlob(
        comparedTo reference: LumaFrame,
        current: LumaFrame,
        in searchRect: CGRect,
        originVisionPoint: CGPoint? = nil
    ) -> CGRect? {
        guard reference.width == current.width,
              reference.height == current.height else {
            return nil
        }

        let width = current.width
        let height = current.height
        let minimumComponentPixels = 3
        let maximumComponentPixels = 140
        // 飛球（白・明色ボールやモーションブラー軌跡）は背景より明るくなるため正の輝度上昇を検出（暗いクラブシャフトや影を除外）
        let positiveBrightnessThreshold = 24
        var visited = [Bool](repeating: false, count: current.values.count)
        var bestComponent: (score: Float, rect: CGRect)?

        for index in current.values.indices {
            guard !visited[index],
                  Int(current.values[index]) - Int(reference.values[index]) >=
                    positiveBrightnessThreshold else {
                continue
            }

            var queue = [index]
            visited[index] = true
            var queueIndex = 0
            var count = 0
            var peakDelta = 0
            var minX = width
            var maxX = 0
            var minY = height
            var maxY = 0

            while queueIndex < queue.count {
                let currentIndex = queue[queueIndex]
                queueIndex += 1
                let x = currentIndex % width
                let y = currentIndex / width
                let delta = Int(current.values[currentIndex]) - Int(reference.values[currentIndex])
                if delta > peakDelta { peakDelta = delta }
                count += 1
                minX = min(minX, x)
                maxX = max(maxX, x)
                minY = min(minY, y)
                maxY = max(maxY, y)

                for neighbor in [
                    (x - 1, y), (x + 1, y),
                    (x, y - 1), (x, y + 1)
                ] where neighbor.0 >= 0 && neighbor.0 < width &&
                        neighbor.1 >= 0 && neighbor.1 < height {
                    let neighborIndex = neighbor.1 * width + neighbor.0
                    if !visited[neighborIndex],
                       Int(current.values[neighborIndex]) -
                       Int(reference.values[neighborIndex]) >= positiveBrightnessThreshold {
                        visited[neighborIndex] = true
                        queue.append(neighborIndex)
                    }
                }
            }

            let compCols = maxX - minX + 1
            let compRows = maxY - minY + 1
            guard count >= minimumComponentPixels,
                  count <= maximumComponentPixels,
                  compCols <= max(6, width / 4),
                  compRows <= max(10, height / 3) else {
                continue
            }

            let paddingX = searchRect.width * 0.02
            let paddingY = searchRect.height * 0.02
            let candidateRect = CGRect(
                x: searchRect.minX +
                    CGFloat(minX) / CGFloat(width) * searchRect.width -
                    paddingX,
                y: searchRect.maxY -
                    CGFloat(maxY + 1) / CGFloat(height) * searchRect.height -
                    paddingY,
                width:
                    CGFloat(compCols) / CGFloat(width) * searchRect.width +
                    paddingX * 2,
                height:
                    CGFloat(compRows) / CGFloat(height) * searchRect.height +
                    paddingY * 2
            ).intersection(CGRect(x: 0, y: 0, width: 1, height: 1))

            if let origin = originVisionPoint {
                let dyUp = candidateRect.midY - origin.y
                let dxAbs = abs(candidateRect.midX - origin.x)
                // ボール原点の真上〜ターゲット方向の打ち出しコーン外（左側のゴルファー身体・フォローの手元）を除外
                guard dyUp >= 0.055,
                      dyUp <= 0.46,
                      dxAbs <= max(0.032, dyUp * 0.28) else {
                    continue
                }
            }

            let score = Float(peakDelta) * 1.5 + Float(min(count, 32))
            if bestComponent == nil || score > bestComponent!.score {
                bestComponent = (score, candidateRect)
            }
        }

        return bestComponent?.rect
    }

    // =====================================================================
    // ★ 映像解析メインループ
    // =====================================================================
    private func runVideoAnalysisLoop(at url: URL) {
        let initialPoint = self.aimPointNormalized ?? CGPoint(x: 0.5, y: 0.72)

        var trackingFrameCount = 0
        var debugFrameCount = 0
        var firstTimestamp: Double? = nil
        
        // インパクト後の実測追跡用
        var invalidTrackingFrames = 0
        
        // ショット検知後に採用できた有効点の数
        var postImpactValidPointCount = 0
        var shouldFinishPostImpactTracking = false
        
        let maxInvalidTrackingFrames = 3
        let maxPostImpactTrackingFrames = 6
        
        // 予測へ移行するために必要な有効点数
        let requiredPostImpactValidPoints = 3
        
        var lastCenter = initialPoint
        var lastCenterPts = CMTime.invalid
        var lastStationaryAtStartPts = CMTime.invalid
        var lastOriginIntactPts = CMTime.invalid
        var recentSamples: [TimedTrackedPoint] = []

        func buildInitialShotSamples(
            startPt: CGPoint,
            filterRate: CGFloat,
            recentSamples: [TimedTrackedPoint],
            terminalPoint: CGPoint,
            terminalPts: CMTime,
            lastStationaryPts: CMTime,
            lastOriginIntactPts: CMTime,
            estimatedStep: CMTime,
            firstTimestamp: Double?
        ) -> (samples: [TimedTrackedPoint], shotTime: Double) {
            var acceptedFlightSamples: [TimedTrackedPoint] = []
            var firstAcceptedOriginalIndex: Int? = nil
            var lastRawPt = startPt

            for (idx, sample) in recentSamples.enumerated() {
                let pt = sample.point
                let dy = lastRawPt.y - pt.y
                let dx = abs(pt.x - lastRawPt.x)
                if dy > 0.002 && pt.y >= terminalPoint.y && dx < dy * 5.0 {
                    if firstAcceptedOriginalIndex == nil {
                        firstAcceptedOriginalIndex = idx
                    }
                    let filtered = CGPoint(
                        x: startPt.x + (pt.x - startPt.x) * filterRate,
                        y: pt.y
                    )
                    acceptedFlightSamples.append(
                        TimedTrackedPoint(
                            point: filtered,
                            presentationTime: sample.presentationTime
                        )
                    )
                    lastRawPt = pt
                }
            }

            if terminalPts.isValid {
                let finalDy = lastRawPt.y - terminalPoint.y
                let finalDx = abs(terminalPoint.x - lastRawPt.x)
                if finalDy > 0.002 && finalDx < finalDy * 5.0 {
                    let filtered = CGPoint(
                        x: startPt.x + (terminalPoint.x - startPt.x) * filterRate,
                        y: terminalPoint.y
                    )
                    acceptedFlightSamples.append(
                        TimedTrackedPoint(
                            point: filtered,
                            presentationTime: terminalPts
                        )
                    )
                }
            }

            let firstFlightPts =
                acceptedFlightSamples.first?.presentationTime ??
                (terminalPts.isValid ? terminalPts : .zero)

            var startSamplePts: CMTime? = nil
            if let firstIdx = firstAcceptedOriginalIndex, firstIdx > 0 {
                let prevPts = recentSamples[firstIdx - 1].presentationTime
                let dt = CMTimeGetSeconds(CMTimeSubtract(firstFlightPts, prevPts))
                if dt >= 0.001 && dt <= 0.12 {
                    startSamplePts = prevPts
                }
            }
            if startSamplePts == nil, lastStationaryPts.isValid {
                let dt = CMTimeGetSeconds(CMTimeSubtract(firstFlightPts, lastStationaryPts))
                if dt >= 0.001 && dt <= 0.12 {
                    startSamplePts = lastStationaryPts
                }
            }
            if startSamplePts == nil, lastOriginIntactPts.isValid {
                let dt = CMTimeGetSeconds(CMTimeSubtract(firstFlightPts, lastOriginIntactPts))
                if dt >= 0.001 && dt <= 0.20 {
                    startSamplePts = lastOriginIntactPts
                }
            }
            let resolvedStartPts =
                startSamplePts ??
                CMTimeSubtract(firstFlightPts, estimatedStep)

            var allSamples: [TimedTrackedPoint] = [
                TimedTrackedPoint(
                    point: startPt,
                    presentationTime: resolvedStartPts
                )
            ]
            allSamples.append(contentsOf: acceptedFlightSamples)

            let startSecs = CMTimeGetSeconds(resolvedStartPts)
            let baseSecs = firstTimestamp ?? startSecs
            let resolvedShotTime = max(0.0, startSecs - baseSecs)
            return (allSamples, resolvedShotTime)
        }
        
        var initialVisionBBox: CGRect? = nil
        var initialBallColor: (r: Float, g: Float, b: Float)? = nil
        var previousTrackerColor: (r: Float, g: Float, b: Float)? = nil
        var recentOriginColorDiffs: [Float] = []
        
        // 原点の色変化が連続したフレーム数
        var consecutiveOriginChangedFrames = 0

        // 上方向へ連続移動したフレーム数
        var consecutiveUpwardMoveFrames = 0

        // 開始位置から離れた場所でVisionが静止したフレーム数
        var consecutiveFrozenAwayFrames = 0

        // Visionが開始位置付近で固定されたまま、
        // 原点の色だけが大きく変化したフレーム数
        var consecutiveImpactDisappearFrames = 0

        var originChangeStartedAt: Double?
        var frozenAwayStartedAt: Double?
        var launchCandidateStartedAt: Double?

        // Rescueを許可する最低条件
        let requiredOriginChangedFrames = 3
        let requiredUpwardMoveFrames = 3
        let analysisFrameInterval = CMTime(value: 1, timescale: 30)
        let requiredOriginChangeDuration = 0.06
        let maximumLaunchCandidateAge = 0.25
        let requiredFrozenAwayDuration = 0.10
        let impactBurstDuration = CMTime(value: 3, timescale: 10)
        
        videoAnalysisTask?.cancel()
        videoAnalysisTask = Task { [weak self] in
            guard let self else { return }
            let asset = AVURLAsset(url: url)
            do {
                let tracks = try await asset.loadTracks(withMediaType: .video)
                guard let videoTrack = tracks.first else { return }
                let naturalSize = try await videoTrack.load(.naturalSize)
                let preferredTransform = try await videoTrack.load(.preferredTransform)
                let nominalFPS = Double(try await videoTrack.load(.nominalFrameRate))
                let effectiveNominalFPS = nominalFPS > 1.0 ? nominalFPS : 30.0
                await MainActor.run {
                    self.activeVideoNominalFPS = effectiveNominalFPS
                }
                let estimatedFrameStep = CMTime(
                    seconds: 1.0 / effectiveNominalFPS,
                    preferredTimescale: 600
                )
                let videoOrientation = Self.cgImageOrientation(from: preferredTransform)
                let transformedRect = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
                let orientedSize = CGSize(
                    width: abs(transformedRect.width),
                    height: abs(transformedRect.height)
                )

                let boxWidth: CGFloat = orientedSize.height > orientedSize.width ? 0.06 : 0.05
                let boxHeight: CGFloat = orientedSize.height > orientedSize.width
                    ? boxWidth * (orientedSize.width / max(orientedSize.height, 1.0))
                    : 0.05
                let rawVisionBBox = CGRect(
                    x: initialPoint.x - boxWidth / 2,
                    y: (1.0 - initialPoint.y) - boxHeight / 2,
                    width: boxWidth,
                    height: boxHeight
                )
                let visionBBox = rawVisionBBox.intersection(
                    CGRect(x: 0, y: 0, width: 1, height: 1)
                )

                var currentObservation: VNDetectedObjectObservation? = VNDetectedObjectObservation(boundingBox: visionBBox)
                var sequenceHandler = VNSequenceRequestHandler()
                let maximumBallBoxWidth = visionBBox.width * 2.5
                let maximumBallBoxHeight = max(visionBBox.height * 2.5, 0.125)
                let originVisionPt = CGPoint(x: initialPoint.x, y: 1.0 - initialPoint.y)
                let orientedAspect = orientedSize.width / max(orientedSize.height, 1.0)
                let coreSpanX: CGFloat = orientedSize.width >= orientedSize.height
                    ? 0.042
                    : (0.042 / max(orientedAspect, 0.25))
                let coreSpanY: CGFloat = orientedSize.width >= orientedSize.height
                    ? (0.042 * orientedAspect)
                    : 0.042
                let ballCoreMonitorRect = CGRect(
                    x: originVisionPt.x - coreSpanX / 2,
                    y: originVisionPt.y - coreSpanY / 2,
                    width: coreSpanX,
                    height: coreSpanY
                ).intersection(CGRect(x: 0, y: 0, width: 1, height: 1))

                // 30fpsの高速打球でも複数フレーム捕捉できるよう、クラブ通過域の少し上から上空まで縦長の打ち出し回廊を確保
                let flightSearchBox = CGRect(
                    x: visionBBox.midX - 0.12,
                    y: visionBBox.maxY + 0.04,
                    width: 0.24,
                    height: 0.56
                ).intersection(CGRect(x: 0, y: 0, width: 1, height: 1))

                let reader = try AVAssetReader(asset: asset)
                let outputSettings: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
                let trackOutput = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: outputSettings)
                reader.add(trackOutput)
                if !reader.startReading() { return }
                
                AppLogger.debug("\n================== 動画解析開始 (orientation: \(videoOrientation.rawValue)) ==================")
                var lastVisionTimestamp = CMTime.invalid
                var burstGate = ImpactBurstGate()
                var ballCoreMonitor = BallCoreMonitor()
                var baselineVisionConfidence: VNConfidence = 0.78
                var isFlightSearchActive = false
                var flightReferenceFrame: LumaFrame?
                var rollingPreImpactFrames: [LumaFrame] = []
                var flightRefUpdateCounter = 0
                var postVanishFlightSamples: [TimedTrackedPoint] = []
                var flightCandidateBox: CGRect?
                var pendingFlightCandidate: (
                    box: CGRect,
                    timestamp: CMTime
                )?
                var lastCoreMLDiagnosticTimestamp = CMTime.invalid
                
                while reader.status == .reading {
                    guard !Task.isCancelled else {
                        reader.cancelReading()
                        break
                    }
                    var observationResult: VNDetectedObjectObservation? = nil
                    var currentPts: CMTime? = nil
                    var isBufferValid = false
                    var shouldProcessFrame = false
                    var originColorDiff: Float = 0.0
                    var trackerColorDiff: Float = 0.0
                    var hasTrackerColorSample = false
                    var latestBallCoreEval: BallCoreEvaluation? = nil
                    var confirmedFlightPair: (
                        first: TimedTrackedPoint,
                        second: TimedTrackedPoint,
                        source: String
                    )? = nil
                    
                    autoreleasepool {
                        if let sampleBuffer = trackOutput.copyNextSampleBuffer() {
                            isBufferValid = true
                            currentPts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
                            let isCoreVanishBurst =
                                ballCoreMonitor.consecutiveMissingFrames > 0 &&
                                ballCoreMonitor.consecutiveMissingFrames <= 12
                            let activeThermalState = ProcessInfo.processInfo.thermalState
                            let effectiveAnalysisInterval: CMTime = {
                                switch activeThermalState {
                                case .serious:
                                    return CMTime(value: 1, timescale: 15)
                                case .critical:
                                    return CMTime(value: 1, timescale: 10)
                                default:
                                    return analysisFrameInterval
                                }
                            }()
                            if let presentationTime = currentPts,
                               isCoreVanishBurst ||
                               burstGate.isBurstActive(at: presentationTime) ||
                                lastVisionTimestamp == .invalid ||
                                CMTimeCompare(
                                    CMTimeSubtract(
                                        presentationTime,
                                        lastVisionTimestamp
                                    ),
                                    effectiveAnalysisInterval
                                ) >= 0 {
                                shouldProcessFrame = true
                                lastVisionTimestamp = presentationTime
                            }
                            if shouldProcessFrame,
                               let presentationTime = currentPts,
                               let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) {
                                if let coreGrid = self.makeBallCoreGrid(
                                    from: pixelBuffer,
                                    in: ballCoreMonitorRect,
                                    orientation: videoOrientation
                                ) {
                                    let eval = ballCoreMonitor.evaluate(
                                        grid: coreGrid,
                                        at: presentationTime
                                    )
                                    latestBallCoreEval = eval

                                    if eval.didJustVanish {
                                        isFlightSearchActive = true
                                        flightCandidateBox = nil
                                        pendingFlightCandidate = nil
                                        postVanishFlightSamples.removeAll()
                                        AppLogger.debug(
                                            "💥 BALL CORE VANISHED " +
                                            "time:\(CMTimeGetSeconds(presentationTime) - (firstTimestamp ?? CMTimeGetSeconds(presentationTime))) " +
                                            "coreDiff:\(eval.minCoreDiff) " +
                                            "ringDiff:\(eval.trimmedRingDiff) " +
                                            "threshold:\(eval.coreGoneThreshold)"
                                        )
                                    } else if !eval.isCoreMissingNow {
                                        postVanishFlightSamples.removeAll()
                                    }
                                }

                                // ボールが静止している間、常に直近（2〜3サンプル前）の背景を上空探索リファレンスとして更新
                                if !(latestBallCoreEval?.isCoreMissingNow ?? false) {
                                    flightRefUpdateCounter += 1
                                    if flightReferenceFrame == nil || flightRefUpdateCounter.isMultiple(of: 3) {
                                        if let freshLuma = self.makeLumaFrame(
                                            from: pixelBuffer,
                                            in: flightSearchBox,
                                            orientation: videoOrientation,
                                            width: 112,
                                            height: 192
                                        ) {
                                            rollingPreImpactFrames.append(freshLuma)
                                            if rollingPreImpactFrames.count > 3 {
                                                rollingPreImpactFrames.removeFirst()
                                            }
                                            flightReferenceFrame = rollingPreImpactFrames.first
                                        }
                                    }
                                }

                                if let obs = currentObservation {
                                    let request = VNTrackObjectRequest(detectedObjectObservation: obs)
                                    request.trackingLevel = .accurate
                                    do {
                                        try sequenceHandler.perform(
                                            [request],
                                            on: pixelBuffer,
                                            orientation: videoOrientation
                                        )

                                        observationResult =
                                            request.results?.first
                                            as? VNDetectedObjectObservation

                                    } catch {
                                        AppLogger.debug(
                                            "❌ Vision tracking error: \(error)"
                                        )

                                        observationResult = nil
                                    }
                                }
                                
                                if initialVisionBBox == nil {
                                    initialVisionBBox = visionBBox
                                    initialBallColor = self.getAverageColor(
                                        from: pixelBuffer,
                                        in: visionBBox,
                                        orientation: videoOrientation
                                    )
                                }
                                if let initBox = initialVisionBBox, let refColor = initialBallColor {
                                    if let currOriginColor = self.getAverageColor(
                                        from: pixelBuffer,
                                        in: initBox,
                                        orientation: videoOrientation
                                    ) {
                                        originColorDiff = self.calculateColorDifference(color1: currOriginColor, color2: refColor)
                                        if originColorDiff < 0.010 && !(latestBallCoreEval?.isCoreMissingNow ?? false) {
                                            lastOriginIntactPts = presentationTime
                                        }
                                    }
                                }
                                if let result = observationResult {
                                    if !(latestBallCoreEval?.isCoreMissingNow ?? false),
                                       result.confidence >= 0.45 {
                                        baselineVisionConfidence =
                                            baselineVisionConfidence * 0.88 + result.confidence * 0.12
                                    }
                                    if let currTrackerColor = self.getAverageColor(
                                        from: pixelBuffer,
                                        in: result.boundingBox,
                                        orientation: videoOrientation
                                    ) {
                                        if let prevColor = previousTrackerColor {
                                            trackerColorDiff = self.calculateColorDifference(color1: currTrackerColor, color2: prevColor)
                                            hasTrackerColorSample = true
                                        }
                                        previousTrackerColor = currTrackerColor
                                    }
                                }

                                let effectiveOriginDiffForBurst = max(
                                    originColorDiff,
                                    (latestBallCoreEval?.isCoreMissingNow ?? false) ? 0.025 : 0.0
                                )
                                if burstGate.evaluate(
                                    at: presentationTime,
                                    duration: impactBurstDuration,
                                    originColorDiff: effectiveOriginDiffForBurst,
                                    trackerColorDiff: trackerColorDiff,
                                    hasTrackerColorSample: hasTrackerColorSample
                                ) {
                                    isFlightSearchActive = true
                                    flightCandidateBox = nil
                                    pendingFlightCandidate = nil
                                }

                                let isCoreSearchWindowActive =
                                    (latestBallCoreEval?.isCoreMissingNow ?? false) &&
                                    ballCoreMonitor.consecutiveMissingFrames <= 10
                                let isImpactBurstActive =
                                    burstGate.isBurstActive(at: presentationTime) ||
                                    isCoreSearchWindowActive

                                var proposedFlightCandidate: (
                                    box: CGRect,
                                    source: String,
                                    confidence: VNConfidence?
                                )?

                                if isImpactBurstActive,
                                   (isFlightSearchActive || isCoreSearchWindowActive),
                                   flightCandidateBox == nil {
                                    let coreMLDetection = self.detectFlightBall(
                                        in: pixelBuffer,
                                        orientation: videoOrientation,
                                        searchBox: flightSearchBox
                                    )

                                    #if DEBUG
                                    if lastCoreMLDiagnosticTimestamp == .invalid ||
                                        CMTimeCompare(
                                            CMTimeSubtract(
                                                presentationTime,
                                                lastCoreMLDiagnosticTimestamp
                                            ),
                                            CMTime(value: 1, timescale: 10)
                                        ) >= 0 {
                                        coreMLDetection.diagnostics.forEach {
                                            AppLogger.debug($0)
                                        }
                                        lastCoreMLDiagnosticTimestamp =
                                            presentationTime
                                    }
                                    #endif

                                    if let coreMLCandidate =
                                        coreMLDetection.candidate {
                                        proposedFlightCandidate = (
                                            coreMLCandidate.box,
                                            "CORE ML",
                                            coreMLCandidate.confidence
                                        )
                                    } else if let reference = flightReferenceFrame,
                                              let current = self.makeLumaFrame(
                                                from: pixelBuffer,
                                                in: flightSearchBox,
                                                orientation: videoOrientation,
                                                width: 112,
                                                height: 192
                                              ),
                                              let motionCandidate = self.movingBlob(
                                                comparedTo: reference,
                                                current: current,
                                                in: flightSearchBox,
                                                originVisionPoint: originVisionPt
                                              ) {
                                        proposedFlightCandidate = (
                                            motionCandidate,
                                            "DIFF",
                                            nil
                                        )
                                    }
                                }

                                if let candidate = proposedFlightCandidate {
                                    if latestBallCoreEval?.isCoreMissingNow ?? false {
                                        let candScreenPt = CGPoint(
                                            x: candidate.box.midX,
                                            y: 1.0 - candidate.box.midY
                                        )
                                        let dyUpFromOrigin = initialPoint.y - candScreenPt.y
                                        let dxAbsFromOrigin = abs(candScreenPt.x - initialPoint.x)
                                        let isWithinLaunchCorridor =
                                            dyUpFromOrigin >= 0.055 &&
                                            dyUpFromOrigin <= 0.46 &&
                                            dxAbsFromOrigin <= max(0.035, dyUpFromOrigin * 0.28)

                                        if isWithinLaunchCorridor {
                                            if let lastFlight = postVanishFlightSamples.last {
                                                if lastFlight.point.y - candScreenPt.y >= 0.012 &&
                                                   abs(candScreenPt.x - lastFlight.point.x) <= 0.06 {
                                                    postVanishFlightSamples.append(
                                                        TimedTrackedPoint(
                                                            point: candScreenPt,
                                                            presentationTime: presentationTime
                                                        )
                                                    )
                                                }
                                            } else {
                                                postVanishFlightSamples.append(
                                                    TimedTrackedPoint(
                                                        point: candScreenPt,
                                                        presentationTime: presentationTime
                                                    )
                                                )
                                            }
                                        }
                                    }

                                    let hasValidatedUpwardMotion: Bool
                                    if let pending = pendingFlightCandidate {
                                        let verticalProgress =
                                            candidate.box.midY - pending.box.midY
                                        let horizontalMovement = abs(
                                            candidate.box.midX - pending.box.midX
                                        )
                                        let elapsedTime = CMTimeGetSeconds(
                                            CMTimeSubtract(
                                                presentationTime,
                                                pending.timestamp
                                            )
                                        )
                                        hasValidatedUpwardMotion =
                                            verticalProgress >= 0.008 &&
                                            verticalProgress <= 0.30 &&
                                            horizontalMovement <= max(0.04, verticalProgress * 0.52) &&
                                            elapsedTime <= 0.15
                                    } else {
                                        hasValidatedUpwardMotion = false
                                    }

                                    if hasValidatedUpwardMotion, let pending = pendingFlightCandidate {
                                        flightCandidateBox = candidate.box
                                        currentObservation =
                                            VNDetectedObjectObservation(
                                                boundingBox: candidate.box
                                            )
                                        sequenceHandler =
                                            VNSequenceRequestHandler()
                                        previousTrackerColor = nil
                                        burstGate.resetTrackerStability()
                                        observationResult = nil
                                        pendingFlightCandidate = nil

                                        if latestBallCoreEval?.isCoreMissingNow ?? false {
                                            let filterRate: CGFloat = 0.35
                                            let rawP1 = CGPoint(x: pending.box.midX, y: 1.0 - pending.box.midY)
                                            let rawP2 = CGPoint(x: candidate.box.midX, y: 1.0 - candidate.box.midY)
                                            let p1 = CGPoint(
                                                x: initialPoint.x + (rawP1.x - initialPoint.x) * filterRate,
                                                y: rawP1.y
                                            )
                                            let p2 = CGPoint(
                                                x: initialPoint.x + (rawP2.x - initialPoint.x) * filterRate,
                                                y: rawP2.y
                                            )
                                            confirmedFlightPair = (
                                                first: TimedTrackedPoint(point: p1, presentationTime: pending.timestamp),
                                                second: TimedTrackedPoint(point: p2, presentationTime: presentationTime),
                                                source: candidate.source
                                            )
                                        }

                                        #if DEBUG
                                        AppLogger.debug(
                                            "🔎 FLIGHT \(candidate.source) CONFIRMED " +
                                            "x:\(candidate.box.midX) " +
                                            "y:\(candidate.box.midY) " +
                                            "w:\(candidate.box.width) " +
                                            "h:\(candidate.box.height) " +
                                            "confidence:\(candidate.confidence ?? 0)"
                                        )
                                        #endif
                                    } else {
                                        pendingFlightCandidate = (
                                            box: candidate.box,
                                            timestamp: presentationTime
                                        )

                                        #if DEBUG
                                        AppLogger.debug(
                                            "🔎 FLIGHT \(candidate.source) PENDING " +
                                            "x:\(candidate.box.midX) " +
                                            "y:\(candidate.box.midY) " +
                                            "confidence:\(candidate.confidence ?? 0)"
                                        )
                                        #endif
                                    }
                                } else if !isImpactBurstActive {
                                    pendingFlightCandidate = nil
                                }

                                if let result = observationResult,
                                   (result.boundingBox.width >
                                        maximumBallBoxWidth ||
                                    result.boundingBox.height >
                                        maximumBallBoxHeight) {
                                    observationResult = nil
                                    currentObservation =
                                        VNDetectedObjectObservation(
                                            boundingBox: isImpactBurstActive
                                                ? flightSearchBox
                                                : visionBBox
                                        )
                                    sequenceHandler =
                                        VNSequenceRequestHandler()
                                    previousTrackerColor = nil
                                    burstGate.resetTrackerStability()
                                    isFlightSearchActive =
                                        isImpactBurstActive
                                    flightCandidateBox = nil

                                    if !isImpactBurstActive {
                                        pendingFlightCandidate = nil
                                        consecutiveOriginChangedFrames = 0
                                        consecutiveUpwardMoveFrames = 0
                                        consecutiveFrozenAwayFrames = 0
                                        consecutiveImpactDisappearFrames = 0
                                        originChangeStartedAt = nil
                                        frozenAwayStartedAt = nil
                                        launchCandidateStartedAt = nil
                                    }
                                } else if let result = observationResult {
                                    // 30fpsで打球後にVisionが空のティーやマット跡に張り付いた場合は上空探索を止めない
                                    let visionMovedClearlyUp = (result.boundingBox.midY - visionBBox.midY) > 0.04
                                    if !isCoreSearchWindowActive || visionMovedClearlyUp {
                                        isFlightSearchActive = false
                                        flightCandidateBox = nil
                                        pendingFlightCandidate = nil
                                    }
                                }
                            }
                        }
                    }
                    
                    if !isBufferValid { break }
                    guard shouldProcessFrame else { continue }
                    guard let pts = currentPts else { continue }
                    
                    debugFrameCount += 1
                    let currentSecs = CMTimeGetSeconds(pts)
                    if firstTimestamp == nil { firstTimestamp = currentSecs }
                    let relativeTime = currentSecs - (firstTimestamp ?? currentSecs)
                    
                    if debugFrameCount % 30 == 0 {
                        AppLogger.debug(
                            """
                            🎞 FRAME CHECK
                            frame: \(debugFrameCount)
                            time: \(currentSecs)
                            readerStatus: \(reader.status.rawValue)
                            hasCurrentObservation: \(currentObservation != nil)
                            hasObservationResult: \(observationResult != nil)
                            """
                        )
                    }
                    
                    let phaseNow =
                        await MainActor.run {
                            self.phase
                        }

                    guard phaseNow == .armed ||
                          phaseNow == .shotTracking else {

                        AppLogger.debug(
                            """
                            🛑 VIDEO LOOP STOPPED BY PHASE
                            frame: \(debugFrameCount)
                            time: \(relativeTime)
                            phase: \(phaseNow.rawValue)
                            """
                        )

                        break
                    }
                    
                    if debugFrameCount % 10 == 0 {
                        if let result = observationResult {
                            let center = CGPoint(
                                x: result.boundingBox.midX,
                                y: 1.0 - result.boundingBox.midY
                            )

                            AppLogger.debug(
                                """
                                🔎 VISION RESULT
                                frame: \(debugFrameCount)
                                time: \(relativeTime)
                                confidence: \(result.confidence)
                                centerX: \(center.x)
                                centerY: \(center.y)
                                bboxWidth: \(result.boundingBox.width)
                                bboxHeight: \(result.boundingBox.height)
                                originColorDiff: \(originColorDiff)
                                coreDiff: \(latestBallCoreEval?.minCoreDiff ?? 0)
                                ringDiff: \(latestBallCoreEval?.trimmedRingDiff ?? 0)
                                trackerColorDiff: \(trackerColorDiff)
                                """
                            )
                        } else {
                            AppLogger.debug(
                                """
                                ⚠️ VISION RESULT NIL
                                frame: \(debugFrameCount)
                                time: \(relativeTime)
                                hasCurrentObservation: \(currentObservation != nil)
                                originColorDiff: \(originColorDiff)
                                coreDiff: \(latestBallCoreEval?.minCoreDiff ?? 0)
                                ringDiff: \(latestBallCoreEval?.trimmedRingDiff ?? 0)
                                """
                            )
                        }
                    }

                    if phaseNow == .armed, let flightPair = confirmedFlightPair {
                        let impactPts = ballCoreMonitor.lastIntactPts.isValid
                            ? ballCoreMonitor.lastIntactPts
                            : CMTimeSubtract(flightPair.first.presentationTime, estimatedFrameStep)
                        let baseSecs = firstTimestamp ?? CMTimeGetSeconds(pts)
                        let resolvedShotTime = max(0.0, CMTimeGetSeconds(impactPts) - baseSecs)

                        AppLogger.debug(
                            """
                            🚨 SHOT ROUTE: imported-flight-confirmed (\(flightPair.source))
                            time: \(relativeTime)
                            shotTime: \(resolvedShotTime)
                            p1: (\(flightPair.first.point.x), \(flightPair.first.point.y))
                            p2: (\(flightPair.second.point.x), \(flightPair.second.point.y))
                            coreDiff: \(latestBallCoreEval?.minCoreDiff ?? 0)
                            """
                        )

                        await MainActor.run {
                            let startPt = self.lockedBallCenter ?? initialPoint
                            let initialSamples = [
                                TimedTrackedPoint(point: startPt, presentationTime: impactPts),
                                flightPair.first,
                                flightPair.second
                            ]
                            self.phase = .shotTracking
                            self.hintText = "ショット検知！弾道をシミュレーション中..."
                            self.tracerPointsNormalized = initialSamples.map(\.point)
                            self.liveTrackedSamples = initialSamples
                            self.videoShotTime = resolvedShotTime
                        }

                        trackingFrameCount = 2
                        postImpactValidPointCount = 2
                        invalidTrackingFrames = 0
                        shouldFinishPostImpactTracking = false
                        lastCenter = flightPair.second.point
                        lastCenterPts = flightPair.second.presentationTime
                        continue
                    }

                    if phaseNow == .armed,
                       let coreEval = latestBallCoreEval,
                       coreEval.isConfirmedDisappearance {
                        let visionCorroboratesDisappearance: Bool
                        if let result = observationResult {
                            let vCenter = CGPoint(
                                x: result.boundingBox.midX,
                                y: 1.0 - result.boundingBox.midY
                            )
                            let vMove = hypot(vCenter.x - lastCenter.x, vCenter.y - lastCenter.y)
                            let vDist = hypot(vCenter.x - initialPoint.x, vCenter.y - initialPoint.y)
                            let confDropped = result.confidence < max(0.68, baselineVisionConfidence * 0.86)
                            let frozenNearTee = vDist <= 0.045 && vMove < 0.0025
                            visionCorroboratesDisappearance = confDropped || frozenNearTee
                        } else {
                            visionCorroboratesDisappearance = true
                        }

                        if visionCorroboratesDisappearance {
                            let impactPts = ballCoreMonitor.lastIntactPts.isValid
                                ? ballCoreMonitor.lastIntactPts
                                : CMTimeSubtract(pts, CMTimeMultiply(estimatedFrameStep, multiplier: 6))
                            let baseSecs = firstTimestamp ?? CMTimeGetSeconds(pts)
                            let resolvedShotTime = max(0.0, CMTimeGetSeconds(impactPts) - baseSecs)
                            let capturedFlight = postVanishFlightSamples

                            AppLogger.debug(
                                """
                                🚨 SHOT ROUTE: imported-ball-disappear
                                time: \(relativeTime)
                                shotTime: \(resolvedShotTime)
                                coreDiff: \(coreEval.minCoreDiff)
                                ringDiff: \(coreEval.trimmedRingDiff)
                                capturedFlightPoints: \(capturedFlight.count)
                                visionConfidence: \(observationResult?.confidence ?? -1)
                                baselineConfidence: \(baselineVisionConfidence)
                                """
                            )

                            await MainActor.run {
                                let startPt = self.lockedBallCenter ?? initialPoint
                                let filterRate: CGFloat = 0.35
                                let usableRising: [TimedTrackedPoint] = capturedFlight.compactMap { sample in
                                    let dyUp = startPt.y - sample.point.y
                                    let dx = sample.point.x - startPt.x
                                    guard dyUp >= 0.05,
                                          dyUp <= 0.46,
                                          abs(dx) <= max(0.035, dyUp * 0.32) else {
                                        return nil
                                    }
                                    return TimedTrackedPoint(
                                        point: CGPoint(x: startPt.x + dx * filterRate, y: sample.point.y),
                                        presentationTime: sample.presentationTime
                                    )
                                }

                                let resolvedSamples: [TimedTrackedPoint]
                                if !usableRising.isEmpty {
                                    resolvedSamples =
                                        [TimedTrackedPoint(point: startPt, presentationTime: impactPts)] +
                                        Array(usableRising.prefix(3))
                                } else {
                                    let syntheticPt = CGPoint(
                                        x: startPt.x,
                                        y: max(0.05, startPt.y - 0.055)
                                    )
                                    let nextPts = CMTimeAdd(impactPts, estimatedFrameStep)
                                    resolvedSamples = [
                                        TimedTrackedPoint(point: startPt, presentationTime: impactPts),
                                        TimedTrackedPoint(point: syntheticPt, presentationTime: nextPts)
                                    ]
                                }

                                self.phase = .shotTracking
                                self.hintText = "ショット検知！弾道をシミュレーション中..."
                                self.tracerPointsNormalized = resolvedSamples.map(\.point)
                                self.liveTrackedSamples = resolvedSamples
                                self.videoShotTime = resolvedShotTime
                            }

                            shouldFinishPostImpactTracking = true
                            currentObservation = nil
                            break
                        }
                    }
                    
                    if let result = observationResult, result.confidence > 0.15 {
                        let center = CGPoint(x: result.boundingBox.midX, y: 1.0 - result.boundingBox.midY)
                        var shouldResetTracker = false
                        
                        await MainActor.run {
                            if debugFrameCount.isMultiple(of: 2) {
                                self.debugBoundingBoxNormalized = CGRect(x: center.x - result.boundingBox.width/2, y: center.y - result.boundingBox.height/2, width: result.boundingBox.width, height: result.boundingBox.height)
                            }
                            
                            if self.phase == .armed {
                                let startPt = self.lockedBallCenter ?? initialPoint
                                let dyFromStart = startPt.y - center.y
                                let dyFromLast = center.y - lastCenter.y
                                let dyUpwardFromLast = lastCenter.y - center.y
                                let dxFromStart = center.x - startPt.x

                                if originColorDiff >= 0.010 {
                                    if originChangeStartedAt == nil {
                                        originChangeStartedAt = relativeTime
                                    }
                                } else {
                                    originChangeStartedAt = nil
                                }

                                let isVerticalLaunchCandidate =
                                    dyFromStart >= 0.024 &&
                                    abs(dxFromStart) <
                                        max(dyFromStart * 2.5, 0.03)

                                if isVerticalLaunchCandidate {
                                    if launchCandidateStartedAt == nil {
                                        launchCandidateStartedAt = relativeTime
                                    }
                                } else if let startedAt = launchCandidateStartedAt,
                                          relativeTime - startedAt >
                                            maximumLaunchCandidateAge {
                                    launchCandidateStartedAt = nil
                                }

                                let hasPendingLaunchCandidate: Bool
                                if let launchCandidateStartedAt {
                                    hasPendingLaunchCandidate =
                                        relativeTime - launchCandidateStartedAt <=
                                        maximumLaunchCandidateAge
                                } else {
                                    hasPendingLaunchCandidate = false
                                }
                                
                                let movementFromLast = hypot(
                                    center.x - lastCenter.x,
                                    center.y - lastCenter.y
                                )

                                let distanceFromStart = hypot(
                                    center.x - startPt.x,
                                    center.y - startPt.y
                                )
                                if distanceFromStart < 0.008 {
                                    lastStationaryAtStartPts = pts
                                }

                                // 開始位置から離れている状態で、ほぼ動かない場合を数える
                                if distanceFromStart > 0.025 &&
                                    movementFromLast < 0.001 {

                                    consecutiveFrozenAwayFrames += 1
                                    if frozenAwayStartedAt == nil {
                                        frozenAwayStartedAt = relativeTime
                                    }
                                } else {
                                    consecutiveFrozenAwayFrames = 0
                                    frozenAwayStartedAt = nil
                                }

                                let isTrackerFrozenAwayFromStart =
                                    !hasPendingLaunchCandidate &&
                                    frozenAwayStartedAt.map {
                                        relativeTime - $0 >=
                                            requiredFrozenAwayDuration
                                    } ?? false
                                
                                if isTrackerFrozenAwayFromStart {
                                    AppLogger.debug(
                                        """
                                        ♻️ TRACKER RESET: frozen away from start
                                        time: \(relativeTime)
                                        frozenFrames: \(consecutiveFrozenAwayFrames)
                                        distanceFromStart: \(distanceFromStart)
                                        movementFromLast: \(movementFromLast)
                                        centerX: \(center.x)
                                        centerY: \(center.y)
                                        """
                                    )

                                    shouldResetTracker = true
                                }
                                
                                // 開始位置の近くで、Visionの追跡枠がほぼ停止しているか
                                let isTrackerFrozenNearStart =
                                    distanceFromStart <= 0.025 &&
                                    movementFromLast < 0.001

                                // 原点の色がインパクト相当まで大きく変化したか
                                let hasStrongOriginChange =
                                    originColorDiff >= 0.015

                                if isTrackerFrozenNearStart &&
                                    hasStrongOriginChange {

                                    consecutiveImpactDisappearFrames += 1
                                } else {
                                    consecutiveImpactDisappearFrames = 0
                                }

                                // 2フレーム連続した場合に、
                                // インパクトによってボールが消えた候補とする
                                let isImpactDisappearCandidate =
                                    consecutiveImpactDisappearFrames >= 2
                                
                                if hasStrongOriginChange ||
                                    consecutiveImpactDisappearFrames > 0 {

                                    AppLogger.debug(
                                        """
                                        💥 IMPACT DISAPPEAR CANDIDATE
                                        time: \(relativeTime)
                                        distanceFromStart: \(distanceFromStart)
                                        movementFromLast: \(movementFromLast)
                                        originDiff: \(originColorDiff)
                                        impactFrames: \(consecutiveImpactDisappearFrames)
                                        frozenNearStart: \(isTrackerFrozenNearStart)
                                        strongOriginChange: \(hasStrongOriginChange)
                                        confirmed: \(isImpactDisappearCandidate)
                                        confidence: \(result.confidence)
                                        """
                                    )
                                }
                                
                                // 原点の色が変化し続けているか
                                if originColorDiff >= 0.010 {
                                    consecutiveOriginChangedFrames += 1
                                } else {
                                    consecutiveOriginChangedFrames = 0
                                }
                                
                                // Vision上の対象が連続して上へ移動しているか
                                if dyUpwardFromLast >= 0.003 {
                                    consecutiveUpwardMoveFrames += 1
                                } else {
                                    consecutiveUpwardMoveFrames = 0
                                }
                                
                                recentOriginColorDiffs.append(originColorDiff)
                                if recentOriginColorDiffs.count > 5 { recentOriginColorDiffs.removeFirst() }
                                
                                let isAnomalyMove = dyFromStart < -0.015 || abs(center.x - startPt.x) > 0.15 || dyFromLast > 0.02
                                let isColorChanged = trackerColorDiff > 0.08
                                
                                if isAnomalyMove || isColorChanged {
                                    let dyFromStartAtLast = startPt.y - lastCenter.y
                                    var stationaryFramesAtLastCenter = 0
                                    for sample in recentSamples.reversed() {
                                        let pt = sample.point
                                        if hypot(pt.x - lastCenter.x, pt.y - lastCenter.y) < 0.005 {
                                            stationaryFramesAtLastCenter += 1
                                        } else {
                                            break
                                        }
                                    }
                                    let distFromStartAtLast = hypot(lastCenter.x - startPt.x, startPt.y - lastCenter.y)
                                    let isSuspiciousStationary = (distFromStartAtLast > 0.005) && (stationaryFramesAtLastCenter >= 5)
                                    
                                    let hasEnoughUpwardDisplacement =
                                    dyFromStartAtLast >= 0.010
                                    
                                    let horizontalMovementIsReasonable =
                                    abs(lastCenter.x - startPt.x) < 0.06
                                    
                                    let originChangedContinuously =
                                    consecutiveOriginChangedFrames >=
                                    requiredOriginChangedFrames
                                    
                                    let movedUpContinuously =
                                    consecutiveUpwardMoveFrames >=
                                    requiredUpwardMoveFrames
                                    
                                    let hasUsableUpwardPoint =
                                    recentSamples.contains { sample in
                                        let point = sample.point
                                        let upwardDistance =
                                        startPt.y - point.y
                                        
                                        let horizontalDistance =
                                        abs(point.x - startPt.x)
                                        
                                        return upwardDistance >= 0.008 &&
                                        horizontalDistance <
                                            max(
                                                upwardDistance * 3.0,
                                                0.03
                                            )
                                    }
                                    
                                    AppLogger.debug(
                                        """
                                        🧪 ANOMALY CANDIDATE
                                        time: \(relativeTime)
                                        isAnomalyMove: \(isAnomalyMove)
                                        isColorChanged: \(isColorChanged)
                                        hasEnoughUpwardDisplacement: \(hasEnoughUpwardDisplacement)
                                        horizontalMovementIsReasonable: \(horizontalMovementIsReasonable)
                                        originChangedContinuously: \(originChangedContinuously)
                                        movedUpContinuously: \(movedUpContinuously)
                                        hasUsableUpwardPoint: \(hasUsableUpwardPoint)
                                        isSuspiciousStationary: \(isSuspiciousStationary)
                                        originFrames: \(consecutiveOriginChangedFrames)
                                        upwardFrames: \(consecutiveUpwardMoveFrames)
                                        originChangeDuration: \(originChangeStartedAt.map { relativeTime - $0 } ?? 0)
                                        launchCandidateAge: \(launchCandidateStartedAt.map { relativeTime - $0 } ?? 0)
                                        dyFromStart: \(dyFromStart)
                                        dyFromStartAtLast: \(dyFromStartAtLast)
                                        dyFromLast: \(dyFromLast)
                                        dxFromStart: \(dxFromStart)
                                        originDiff: \(originColorDiff)
                                        trackerDiff: \(trackerColorDiff)
                                        confidence: \(result.confidence)
                                        """
                                    )
                                    
                                    if hasEnoughUpwardDisplacement &&
                                        horizontalMovementIsReasonable &&
                                        originChangedContinuously &&
                                        movedUpContinuously &&
                                        hasUsableUpwardPoint &&
                                        !isSuspiciousStationary &&
                                        !isTrackerFrozenAwayFromStart {
                                        
                                        AppLogger.debug(
                                            """
                                            🚨 SHOT ROUTE: imported-anomaly
                                            time: \(relativeTime)
                                            originFrames: \(consecutiveOriginChangedFrames)
                                            upwardFrames: \(consecutiveUpwardMoveFrames)
                                            dyFromStart: \(dyFromStart)
                                            dyFromStartAtLast: \(dyFromStartAtLast)
                                            dyFromLast: \(dyFromLast)
                                            dxFromStart: \(dxFromStart)
                                            originDiff: \(originColorDiff)
                                            trackerDiff: \(trackerColorDiff)
                                            confidence: \(result.confidence)
                                            bboxWidth: \(result.boundingBox.width)
                                            bboxHeight: \(result.boundingBox.height)
                                            """
                                        )
                                        
                                        self.phase = .shotTracking
                                        self.hintText = "ショット検知！弾道をシミュレーション中..."
                                        let filterRate: CGFloat = 0.3
                                        let initialShot = buildInitialShotSamples(
                                            startPt: startPt,
                                            filterRate: filterRate,
                                            recentSamples: recentSamples,
                                            terminalPoint: lastCenter,
                                            terminalPts: lastCenterPts,
                                            lastStationaryPts: lastStationaryAtStartPts,
                                            lastOriginIntactPts: lastOriginIntactPts,
                                            estimatedStep: estimatedFrameStep,
                                            firstTimestamp: firstTimestamp
                                        )
                                        self.tracerPointsNormalized = initialShot.samples.map(\.point)
                                        self.liveTrackedSamples = initialShot.samples
                                        self.videoShotTime = initialShot.shotTime
                                        
                                        trackingFrameCount = 0
                                        invalidTrackingFrames = 0
                                        postImpactValidPointCount = 0
                                        shouldFinishPostImpactTracking = false
                                        
                                        shouldResetTracker = false
                                    } else {
                                        // 明確に不正な方向へ移動した場合だけ追跡をリセットする
                                        let clearlyInvalidMovement =
                                        dyFromStart < -0.015 ||
                                        abs(dxFromStart) > 0.15
                                        
                                        shouldResetTracker =
                                            shouldResetTracker ||
                                            clearlyInvalidMovement
                                    }
                                } else {
                                    recentSamples.append(
                                        TimedTrackedPoint(
                                            point: center,
                                            presentationTime: pts
                                        )
                                    )
                                    if recentSamples.count > 15 { recentSamples.removeFirst() }
                                    
                                    if dyFromStart > 0.024 {
                                        let isCurrentlyMovingUp = dyUpwardFromLast > 0.005
                                        let isVerticalDominant = abs(dxFromStart) < dyFromStart * 2.5
                                        var framesSinceMoved = 0
                                        for sample in recentSamples.reversed() {
                                            if (startPt.y - sample.point.y) > 0.01 {
                                                framesSinceMoved += 1
                                            } else {
                                                break
                                            }
                                        }
                                        
                                        let isBallMissing =
                                        originChangeStartedAt.map {
                                            relativeTime - $0 >=
                                                requiredOriginChangeDuration
                                        } ?? false
                                        
                                        let hasRecentLaunchCandidate =
                                        hasPendingLaunchCandidate
                                        
                                        let hasEnoughUpwardDisplacement =
                                        dyFromStart >= 0.024
                                        
                                        let hasConsecutiveUpwardMovement =
                                        consecutiveUpwardMoveFrames >=
                                        requiredUpwardMoveFrames
                                        
                                        AppLogger.debug(
                                            """
                                            🧪 NORMAL CANDIDATE
                                            time: \(relativeTime)
                                            isBallMissing: \(isBallMissing)
                                            hasRecentLaunchCandidate: \(hasRecentLaunchCandidate)
                                            hasEnoughUpwardDisplacement: \(hasEnoughUpwardDisplacement)
                                            hasConsecutiveUpwardMovement: \(hasConsecutiveUpwardMovement)
                                            isCurrentlyMovingUp: \(isCurrentlyMovingUp)
                                            isVerticalDominant: \(isVerticalDominant)
                                            originFrames: \(consecutiveOriginChangedFrames)
                                            upwardFrames: \(consecutiveUpwardMoveFrames)
                                            framesSinceMoved: \(framesSinceMoved)
                                            dyFromStart: \(dyFromStart)
                                            dyFromLast: \(dyFromLast)
                                            dxFromStart: \(dxFromStart)
                                            originDiff: \(originColorDiff)
                                            trackerDiff: \(trackerColorDiff)
                                            """
                                        )
                                        
                                        if isBallMissing &&
                                            hasRecentLaunchCandidate &&
                                            hasEnoughUpwardDisplacement &&
                                            hasConsecutiveUpwardMovement &&
                                            isVerticalDominant &&
                                            !isTrackerFrozenAwayFromStart {
                                            
                                            AppLogger.debug(
                                                """
                                                🚨 SHOT ROUTE: imported-normal
                                                originFrames: \(consecutiveOriginChangedFrames)
                                                upwardFrames: \(consecutiveUpwardMoveFrames)
                                                dyFromStart: \(dyFromStart)
                                                dxFromStart: \(dxFromStart)
                                                originDiff: \(originColorDiff)
                                                trackerDiff: \(trackerColorDiff)
                                                """
                                            )

                                            self.phase = .shotTracking
                                            
                                            self.hintText = "ショット検知！弾道をシミュレーション中..."
                                            let filterRate: CGFloat = 0.3
                                            let initialShot = buildInitialShotSamples(
                                                startPt: startPt,
                                                filterRate: filterRate,
                                                recentSamples: recentSamples,
                                                terminalPoint: center,
                                                terminalPts: pts,
                                                lastStationaryPts: lastStationaryAtStartPts,
                                                lastOriginIntactPts: lastOriginIntactPts,
                                                estimatedStep: estimatedFrameStep,
                                                firstTimestamp: firstTimestamp
                                            )
                                            self.tracerPointsNormalized = initialShot.samples.map(\.point)
                                            self.liveTrackedSamples = initialShot.samples
                                            self.videoShotTime = initialShot.shotTime
                                            
                                            trackingFrameCount = 0
                                            invalidTrackingFrames = 0
                                            postImpactValidPointCount = 0
                                            shouldFinishPostImpactTracking = false
                                            
                                            shouldResetTracker = false
                                            
                                        } else {
                                            let clearlyInvalidMovement =
                                            dyFromStart < -0.015 ||
                                            abs(dxFromStart) > 0.15
                                            
                                            shouldResetTracker =
                                                shouldResetTracker ||
                                                clearlyInvalidMovement
                                        }
                                    }
                                }
                            } else if self.phase == .shotTracking {
                                trackingFrameCount += 1
                                
                                var filteredCenter = center
                                
                                if let startPt = self.lockedBallCenter {
                                    let dxFromStart = center.x - startPt.x
                                    let filterRate: CGFloat = 0.3
                                    
                                    filteredCenter = CGPoint(
                                        x: startPt.x + dxFromStart * filterRate,
                                        y: center.y
                                    )
                                }
                                
                                var isValidTrackingPoint = true
                                
                                // 高速移動中は一時的に信頼度が低下するため、
                                // 1回の低下では追跡を終了しない
                                if result.confidence < 0.20 {
                                    isValidTrackingPoint = false
                                }
                                
                                // 高速ボールはブラーで色が変わるため、
                                // armed時より緩い条件にする
                                if trackerColorDiff > 0.16 {
                                    isValidTrackingPoint = false
                                }
                                
                                if let lastPt = self.tracerPointsNormalized.last {
                                    let deltaX = filteredCenter.x - lastPt.x
                                    let deltaY = filteredCenter.y - lastPt.y
                                    
                                    let horizontalMove = abs(deltaX)
                                    let verticalMove = abs(deltaY)
                                    let totalMove = hypot(deltaX, deltaY)
                                    
                                    let directionIsAcceptable: Bool
                                    
                                    if trackingFrameCount <= 3 {
                                        // 左上原点なので、上方向はdeltaYがマイナス。
                                        // 0.002未満の小さな下方向ノイズまでは許容する。
                                        directionIsAcceptable = deltaY < 0.002
                                    } else {
                                        directionIsAcceptable = true
                                    }
                                    
                                    let moveIsLargeEnough =
                                    totalMove > 0.0015
                                    
                                    let moveIsNotExcessive =
                                    totalMove < 0.10
                                    
                                    let horizontalMoveIsReasonable =
                                    horizontalMove < 0.05 ||
                                    horizontalMove < max(
                                        verticalMove * 6.0,
                                        0.015
                                    )
                                    
                                    if !directionIsAcceptable ||
                                        !moveIsLargeEnough ||
                                        !moveIsNotExcessive ||
                                        !horizontalMoveIsReasonable {
                                        
                                        isValidTrackingPoint = false
                                    }
                                }
                                
                                var didAppendPostImpactPoint = false
                                
                                if isValidTrackingPoint {
                                    if let lastPt = self.tracerPointsNormalized.last {
                                        let distance = hypot(
                                            filteredCenter.x - lastPt.x,
                                            filteredCenter.y - lastPt.y
                                        )
                                        
                                        if distance > 0.0015 {
                                            self.tracerPointsNormalized.append(
                                                filteredCenter
                                            )
                                            self.liveTrackedSamples.append(
                                                TimedTrackedPoint(
                                                    point: filteredCenter,
                                                    presentationTime: pts
                                                )
                                            )
                                            
                                            postImpactValidPointCount += 1
                                            didAppendPostImpactPoint = true
                                            
                                            AppLogger.debug(
                                                "✅ インパクト後の有効点 " +
                                                "\(postImpactValidPointCount)/" +
                                                "\(requiredPostImpactValidPoints) " +
                                                "distance:\(distance)"
                                            )
                                        }
                                        
                                    } else {
                                        self.tracerPointsNormalized.append(
                                            filteredCenter
                                        )
                                        self.liveTrackedSamples.append(
                                            TimedTrackedPoint(
                                                point: filteredCenter,
                                                presentationTime: pts
                                            )
                                        )
                                        
                                        postImpactValidPointCount += 1
                                        didAppendPostImpactPoint = true
                                        
                                        AppLogger.debug(
                                            "✅ インパクト後の最初の有効点 " +
                                            "\(postImpactValidPointCount)/" +
                                            "\(requiredPostImpactValidPoints)"
                                        )
                                    }
                                }
                                
                                if didAppendPostImpactPoint {
                                    invalidTrackingFrames = 0
                                    
                                } else {
                                    invalidTrackingFrames += 1
                                    
                                    AppLogger.debug(
                                        "⚠️ インパクト後の無効点 " +
                                        "\(invalidTrackingFrames)/" +
                                        "\(maxInvalidTrackingFrames) " +
                                        "confidence:\(result.confidence) " +
                                        "colorDiff:\(trackerColorDiff)"
                                    )
                                }
                                
                                let hasEnoughMeasuredPoints =
                                postImpactValidPointCount >=
                                requiredPostImpactValidPoints
                                
                                let reachedFrameLimit =
                                trackingFrameCount >=
                                maxPostImpactTrackingFrames
                                
                                let reachedInvalidLimit =
                                invalidTrackingFrames >=
                                maxInvalidTrackingFrames
                                
                                if reachedFrameLimit ||
                                    reachedInvalidLimit ||
                                    hasEnoughMeasuredPoints {
                                    
                                    AppLogger.debug(
                                        "🏁 実測追跡を終了 " +
                                        "frames:\(trackingFrameCount) " +
                                        "validPoints:\(postImpactValidPointCount) " +
                                        "invalid:\(invalidTrackingFrames)"
                                    )
                                    
                                    shouldFinishPostImpactTracking = true
                                }
                            }
                        }
                        
                        if shouldResetTracker {
                            currentObservation =
                                VNDetectedObjectObservation(
                                    boundingBox: visionBBox
                                )

                            lastCenter = initialPoint
                            lastCenterPts = .invalid
                            lastStationaryAtStartPts = .invalid
                            recentSamples.removeAll()

                            sequenceHandler =
                                VNSequenceRequestHandler()

                            previousTrackerColor = nil
                            burstGate.resetTrackerStability()
                            recentOriginColorDiffs.removeAll()

                            consecutiveOriginChangedFrames = 0
                            consecutiveUpwardMoveFrames = 0
                            consecutiveFrozenAwayFrames = 0
                            consecutiveImpactDisappearFrames = 0
                            originChangeStartedAt = nil
                            frozenAwayStartedAt = nil
                            launchCandidateStartedAt = nil
                        } else {
                            if self.phase == .shotTracking &&
                                shouldFinishPostImpactTracking {
                                
                                currentObservation = nil
                                
                            } else if self.phase == .shotTracking,
                                      let shotObservation = observationResult {
                                
                                let originalBox = shotObservation.boundingBox
                                
                                let maximumWidth: CGFloat = 0.14
                                let maximumHeight: CGFloat = 0.14
                                
                                let expandedWidth = min(
                                    originalBox.width + 0.04,
                                    maximumWidth
                                )
                                
                                let expandedHeight = min(
                                    originalBox.height + 0.04,
                                    maximumHeight
                                )
                                
                                var expandedBox = CGRect(
                                    x: originalBox.midX - expandedWidth / 2,
                                    y: originalBox.midY - expandedHeight / 2,
                                    width: expandedWidth,
                                    height: expandedHeight
                                )
                                
                                expandedBox = expandedBox.intersection(
                                    CGRect(x: 0, y: 0, width: 1, height: 1)
                                )
                                
                                if expandedBox.width > 0 &&
                                    expandedBox.height > 0 {
                                    
                                    currentObservation =
                                    VNDetectedObjectObservation(
                                        boundingBox: expandedBox
                                    )
                                    
                                } else {
                                    currentObservation = nil
                                }
                                
                            } else if self.phase == .armed {
                                let isImpactBurstActive =
                                    burstGate.isBurstActive(at: pts)

                                if isImpactBurstActive {
                                    let expandedBox = result.boundingBox
                                        .insetBy(dx: -0.05, dy: -0.08)
                                        .intersection(
                                            CGRect(
                                                x: 0,
                                                y: 0,
                                                width: 1,
                                                height: 1
                                            )
                                        )

                                    currentObservation =
                                        expandedBox.width > 0 &&
                                        expandedBox.height > 0
                                        ? VNDetectedObjectObservation(
                                            boundingBox: expandedBox
                                        )
                                        : result
                                } else {
                                    currentObservation = result
                                }
                                
                            } else {
                                currentObservation = nil
                            }
                            lastCenter = center
                            lastCenterPts = pts
                        }
                        
                    } else {
                        var isSavedByRescue = false
                        await MainActor.run {
                            if self.phase == .armed {
                                let startPt =
                                self.lockedBallCenter ?? initialPoint
                                
                                let dyFromStart =
                                startPt.y - lastCenter.y
                                
                                recentOriginColorDiffs.append(originColorDiff)
                                
                                if recentOriginColorDiffs.count > 5 {
                                    recentOriginColorDiffs.removeFirst()
                                }
                                
                                // Visionが対象を見失ったRescueフレームでも、
                                // 原点の色変化を連続回数へ反映する
                                if originColorDiff >= 0.010 {
                                    consecutiveOriginChangedFrames += 1
                                } else {
                                    consecutiveOriginChangedFrames = 0
                                }
                                
                                var stationaryFramesAtLastCenter = 0
                                
                                for sample in recentSamples.reversed() {
                                    let pt = sample.point
                                    if hypot(pt.x - lastCenter.x, pt.y - lastCenter.y) < 0.005 {
                                        stationaryFramesAtLastCenter += 1
                                    } else {
                                        break
                                    }
                                }
                                let distFromStart = hypot(lastCenter.x - startPt.x, startPt.y - lastCenter.y)
                                let isSuspiciousStationary = (distFromStart > 0.005) && (stationaryFramesAtLastCenter >= 5)
                                
                                let hasClearlyMovedUp =
                                dyFromStart >= 0.008
                                
                                let horizontalMoveIsSmall =
                                abs(lastCenter.x - startPt.x) < 0.06
                                
                                let originChangedContinuously =
                                consecutiveOriginChangedFrames >=
                                requiredOriginChangedFrames
                                
                                let movedUpContinuously =
                                consecutiveUpwardMoveFrames >=
                                requiredUpwardMoveFrames
                                
                                let hasUsableFlightPoint =
                                recentSamples.contains { sample in
                                    let point = sample.point
                                    let upwardDistance =
                                    startPt.y - point.y
                                    
                                    let horizontalDistance =
                                    abs(point.x - startPt.x)
                                    
                                    return upwardDistance >= 0.008 &&
                                    horizontalDistance <
                                        max(upwardDistance * 3.0, 0.03)
                                }
                                
                                if hasClearlyMovedUp &&
                                    horizontalMoveIsSmall &&
                                    originChangedContinuously &&
                                    movedUpContinuously &&
                                    hasUsableFlightPoint &&
                                    !isSuspiciousStationary {
                                    
                                    isSavedByRescue = true
                                    
                                    AppLogger.debug(
                                        """
                                        🚨 SHOT ROUTE: imported-rescue
                                        time: \(relativeTime)
                                        originFrames: \(consecutiveOriginChangedFrames)
                                        upwardFrames: \(consecutiveUpwardMoveFrames)
                                        dyFromStart: \(dyFromStart)
                                        originDiff: \(originColorDiff)
                                        recentPointCount: \(recentSamples.count)
                                        lastCenterX: \(lastCenter.x)
                                        lastCenterY: \(lastCenter.y)
                                        """
                                    )

                                    self.phase = .shotTracking
                                    self.hintText =
                                    "ショット検知！弾道をシミュレーション中..."
                                    
                                    let filterRate: CGFloat = 0.3
                                    let initialShot = buildInitialShotSamples(
                                        startPt: startPt,
                                        filterRate: filterRate,
                                        recentSamples: recentSamples,
                                        terminalPoint: lastCenter,
                                        terminalPts: lastCenterPts,
                                        lastStationaryPts: lastStationaryAtStartPts,
                                        lastOriginIntactPts: lastOriginIntactPts,
                                        estimatedStep: estimatedFrameStep,
                                        firstTimestamp: firstTimestamp
                                    )
                                    self.tracerPointsNormalized = initialShot.samples.map(\.point)
                                    self.liveTrackedSamples = initialShot.samples
                                    self.videoShotTime = initialShot.shotTime
                                }
                            }
                        }
                        if isSavedByRescue {
                            trackingFrameCount = 0
                            invalidTrackingFrames = 0
                            postImpactValidPointCount = 0
                            
                            // Visionが対象を見失った状態なので、
                            // 初期位置から追跡を再開せず予測へ移行する
                            shouldFinishPostImpactTracking = true
                            currentObservation = nil
                            
                        } else {
                            let phaseNow2 = await MainActor.run {
                                self.phase
                            }
                            
                            if phaseNow2 == .armed {
                                let isImpactBurstActive =
                                    burstGate.isBurstActive(at: pts)

                                if isFlightSearchActive &&
                                    isImpactBurstActive {
                                    currentObservation =
                                        VNDetectedObjectObservation(
                                            boundingBox:
                                                flightCandidateBox ??
                                                flightSearchBox
                                        )
                                } else {
                                    currentObservation =
                                        VNDetectedObjectObservation(
                                            boundingBox: visionBBox
                                        )

                                    lastCenter = initialPoint
                                    lastCenterPts = .invalid
                                    lastStationaryAtStartPts = .invalid
                                    recentSamples.removeAll()
                                    sequenceHandler =
                                        VNSequenceRequestHandler()

                                    previousTrackerColor = nil
                                    burstGate.resetTrackerStability()
                                    recentOriginColorDiffs.removeAll()

                                    consecutiveOriginChangedFrames = 0
                                    consecutiveUpwardMoveFrames = 0
                                    consecutiveFrozenAwayFrames = 0
                                    consecutiveImpactDisappearFrames = 0
                                }
                            } else if phaseNow2 == .shotTracking {
                                invalidTrackingFrames += 1
                                
                                AppLogger.debug(
                                    "⚠️ ショット後にVision結果なし " +
                                    "\(invalidTrackingFrames)/\(maxInvalidTrackingFrames)"
                                )
                                
                                if invalidTrackingFrames >= maxInvalidTrackingFrames {
                                    shouldFinishPostImpactTracking = true
                                    currentObservation = nil
                                    
                                } else if currentObservation == nil {
                                    currentObservation = VNDetectedObjectObservation(
                                        boundingBox: visionBBox
                                    )
                                }
                                
                            } else {
                                currentObservation = nil
                            }
                        }
                    }
                    let phaseAfterProcessing = await MainActor.run {
                        self.phase
                    }
                    
                    if currentObservation == nil &&
                        phaseAfterProcessing == .shotTracking {
                        
                        break
                    }
                    
                    try? await Task.sleep(nanoseconds: 5_000_000)
                }
                
                AppLogger.debug(
                    """
                    🏁 VIDEO LOOP ENDED
                    readerStatus: \(reader.status.rawValue)
                    readerError: \(String(describing: reader.error))
                    processedFrames: \(debugFrameCount)
                    currentObservationExists: \(currentObservation != nil)
                    shouldFinishPostImpactTracking: \(shouldFinishPostImpactTracking)
                    """
                )
                
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    if self.phase == .armed {
                        self.hintText = "検知できませんでした。もう一度タップしてください。"
                        self.phase = .idle
                        self.debugBoundingBoxNormalized = nil
                    } else if self.phase == .shotTracking {
                        self.forceEndAndSave()
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run { self.hintText = "動画の読み込みエラーが発生しました"; self.phase = .idle }
            }
        }
    }

    private func setupCallbacks() {
        camera.onDebugBoundingBox = { [weak self] viewNormBox in
            DispatchQueue.main.async {
                self?.debugBoundingBoxNormalized = viewNormBox
                if self?.phase == .armed, self?.lockedBallCenter == nil, let box = viewNormBox { self?.lockedBallCenter = CGPoint(x: box.midX, y: box.midY) }
            }
        }
        camera.onAutoLockComplete = { [weak self] in
            DispatchQueue.main.async {
                self?.isWaitingToSearchForNextBall = false
                self?.phase = .armed
                self?.hintText = "ロック＆録画開始！いつでも打てます"
                if let box = self?.debugBoundingBoxNormalized { self?.lockedBallCenter = CGPoint(x: box.midX, y: box.midY) }
            }
        }
        camera.onRecordingPreparing = { [weak self] in
            DispatchQueue.main.async {
                guard let self, !self.isVideoMode else { return }
                self.isRecording = false
                if self.phase == .armed {
                    self.hintText = "録画を準備中...少々お待ちください"
                }
            }
        }
        camera.onRecordingReady = { [weak self] in
            DispatchQueue.main.async {
                guard let self, !self.isVideoMode else { return }
                if self.phase == .armed {
                    self.hintText = self.isContinuousAutoMode
                        ? "位置を補正＆録画開始！いつでも打てます"
                        : "準備完了（手動ロック）：いつでも打てます"
                }
            }
        }
        camera.onRecordingStateChanged = { [weak self] isRec in
            DispatchQueue.main.async {
                guard let self else {
                    return
                }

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
        camera.onVideoSaved = { [weak self] in DispatchQueue.main.async { self?.hintText = "動画をカメラロールに保存しました！" } }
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
                self?.hintText = message
                self?.phase = .idle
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
                    self.armedRecordingURL = nil
                    self.debugBoundingBoxNormalized = nil
                    if self.phase != .idle {
                        self.phase = .idle
                    }
                    self.hintText = message ?? "システムの割り込みによりカメラを一時停止しました"
                } else if self.phase == .idle {
                    self.hintText = "ボールをタップ、またはAuto Modeを開始"
                }
            }
        }
        camera.onTrackedPoint = { [weak self] point, presentationTime in
            guard let self else {
                return
            }

            DispatchQueue.main.async {
                // インポート動画の追跡点はrunVideoAnalysisLoopで管理するため、
                // CameraManagerから届くライブカメラ用の追跡点は無視する
                guard !self.isVideoMode else {
                    AppLogger.debug(
                        "⚠️ CameraManager.onTrackedPoint ignored in video mode"
                    )
                    return
                }

                // ライブカメラでショット追跡中の場合だけ点を追加する
                guard self.phase == .shotTracking else {
                    return
                }

                var filteredPoint = point

                if let startPt = self.lockedBallCenter {
                    let dx = point.x - startPt.x

                    let filterRate: CGFloat = 0.3

                    filteredPoint = CGPoint(
                        x: startPt.x + dx * filterRate,
                        y: point.y
                    )
                }

                // 最初の点としてボールのロック位置を追加する
                if self.tracerPointsNormalized.isEmpty,
                   let startPt = self.lockedBallCenter {

                    self.tracerPointsNormalized.append(
                        startPt
                    )
                    self.liveTrackedSamples.append(
                        TimedTrackedPoint(
                            point: startPt,
                            presentationTime: presentationTime
                        )
                    )
                }

                self.tracerPointsNormalized.append(
                    filteredPoint
                )
                self.liveTrackedSamples.append(
                    TimedTrackedPoint(
                        point: filteredPoint,
                        presentationTime: presentationTime
                    )
                )

                self.camera.pointsToDraw =
                    self.tracerPointsNormalized
            }
        }
        camera.onShotBegan = { [weak self] in
            DispatchQueue.main.async {
                guard let self else {
                    return
                }

                guard !self.isVideoMode else {
                    AppLogger.debug(
                        "⚠️ CameraManager.onShotBegan ignored in video mode"
                    )
                    return
                }

                AppLogger.debug(
                    "🚨 SHOT ROUTE: CameraManager.onShotBegan"
                )

                self.finishTracerRevealImmediately()
                self.phase = .shotTracking
                self.hintText =
                    "ショット検知！弾道をシミュレーション中..."
            }
        }
        
        camera.onShotEnded = { [weak self] in
            guard let self else {
                return
            }

            DispatchQueue.main.async {
                guard !self.isVideoMode else {
                    AppLogger.debug(
                        "⚠️ CameraManager.onShotEnded ignored in video mode"
                    )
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
                    self.hintText =
                        "計測完了！動画を合成保存します..."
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
            guard let self else {
                return
            }

            DispatchQueue.main.async {
                // インポート動画の追跡はrunVideoAnalysisLoopで管理するため、
                // CameraManagerからの追跡喪失通知は無視する
                guard !self.isVideoMode else {
                    AppLogger.debug(
                        "⚠️ CameraManager.onTrackingLost ignored in video mode"
                    )
                    return
                }

                // ここから下はライブカメラ専用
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
                        self.hintText =
                            "計測完了（途切れ）：先を予測保存します"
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
                        self.hintText = "次のボールを探しています"
                    } else {
                        self.phase = .idle
                        self.hintText =
                            "ボールを見失いました"
                    }
                    self.debugBoundingBoxNormalized = nil
                }
            }
        }
    }

    func runBallisticSimulation() {
        guard let startPt =
                lockedBallCenter ??
                tracerPointsNormalized.first else {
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

        for (index, point) in rawPoints.enumerated() {
            let clampedPoint = CGPoint(
                x: min(max(point.x, 0.0), 1.0),
                y: min(max(point.y, 0.0), 1.0)
            )

            if let last = measuredPoints.last {
                let distance = hypot(
                    clampedPoint.x - last.x,
                    clampedPoint.y - last.y
                )
                let dyUp = last.y - clampedPoint.y
                let dxAbs = abs(clampedPoint.x - last.x)
                let isValidRisingLaunchStep =
                    dyUp > 0.0015 &&
                    dxAbs <= max(0.09, dyUp * 0.65)
                let maxAllowedStep: CGFloat = isValidRisingLaunchStep
                    ? 0.68
                    : (isVideoMode ? 0.25 : 0.14)

                if distance >= 0.0015 &&
                    distance <= maxAllowedStep {

                    measuredPoints.append(clampedPoint)
                    if hasPresentationTimes {
                        measuredPresentationTimes.append(
                            rawSamples[index].presentationTime
                        )
                    }
                }
            } else {
                measuredPoints.append(clampedPoint)
                if hasPresentationTimes {
                    measuredPresentationTimes.append(
                        rawSamples[index].presentationTime
                    )
                }
            }
        }

        // ショット確定後に実測点が1点しか残らなかった場合でも、早期リターンせずクラブ別フォールバック初速で必ず3D上昇＋落下弾道と数値を生成する
        if measuredPoints.count < 2 {
            let origin = measuredPoints.first ?? CGPoint(
                x: min(max(startPt.x, 0.0), 1.0),
                y: min(max(startPt.y, 0.0), 1.0)
            )
            let syntheticSecond = CGPoint(
                x: origin.x,
                y: max(0.05, origin.y - 0.055)
            )
            measuredPoints = [origin, syntheticSecond]
            measuredPresentationTimes.removeAll()
        }

        let fallbackFPS = Double(
            max(isVideoMode ? activeVideoNominalFPS : 60.0, 1.0)
        )
        let fallbackMeasuredTime =
            Double(max(1, measuredPoints.count - 1)) / fallbackFPS

        let measuredTime: Double
        if let firstTime = measuredPresentationTimes.first,
           let lastTime = measuredPresentationTimes.last {
            let duration = CMTimeGetSeconds(
                CMTimeSubtract(lastTime, firstTime)
            )
            measuredTime =
                duration > 0
                ? duration
                : fallbackMeasuredTime
        } else {
            measuredTime = fallbackMeasuredTime
        }

        let isPortraitSpace: Bool
        if isVideoMode, let thumbSize = videoThumbnail?.size {
            isPortraitSpace = thumbSize.height > thumbSize.width
        } else {
            isPortraitSpace = false
        }

        let simInput = BallisticSimulationInput(
            measuredPoints: measuredPoints,
            measuredDurationSeconds: measuredTime,
            club: selectedClub,
            horizontalFOVDegrees: camera.currentHorizontalFOVDegrees,
            zoomScale: isVideoMode ? 1.0 : currentZoomScale,
            isPortraitSpace: isPortraitSpace
        )

        let simResult = Self.simulate3DLaserTrajectory(simInput)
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
        hintText = message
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
    
    private func firstRealPointCoordinate() -> CGPoint { return self.lockedBallCenter ?? self.aimPointNormalized ?? CGPoint(x: 0.5, y: 0.72) }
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

        Task { [weak self] in
            let finishExportCleanup: () -> Void = {
                DispatchQueue.main.async {
                    guard let self else {
                        try? FileManager.default.removeItem(at: rawURL)
                        return
                    }
                    self.activeExportVideoURLs.remove(rawURL)
                    if self.currentVideoURL != rawURL {
                        try? FileManager.default.removeItem(at: rawURL)
                    }
                }
            }

            guard let self else {
                finishExportCleanup()
                return
            }

            let asset = AVURLAsset(url: rawURL)
            do {
                guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
                    finishExportCleanup()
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
                guard let compVideoTrack = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                    finishExportCleanup()
                    return
                }
                try compVideoTrack.insertTimeRange(timeRange, of: videoTrack, at: .zero)
                if let audioTrack = try await asset.loadTracks(withMediaType: .audio).first {
                    if let compAudioTrack = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) { try compAudioTrack.insertTimeRange(timeRange, of: audioTrack, at: .zero) }
                }
                
                let parentLayer = CALayer(); parentLayer.frame = CGRect(origin: .zero, size: renderSize)
                let videoLayer = CALayer(); videoLayer.frame = parentLayer.bounds
                let overlayLayer = CALayer(); overlayLayer.frame = parentLayer.bounds
                parentLayer.addSublayer(videoLayer); parentLayer.addSublayer(overlayLayer)
                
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
                
                let apexPointNorm = compDataPoints.indices.contains(apexIndex) ? compDataPoints[apexIndex] : CGPoint(x: 0.5, y: 0.4); let lastPointNorm = compDataPoints.last ?? CGPoint(x: 0.6, y: 0.6)
                let apexX = apexPointNorm.x * renderSize.width; let apexY = (1.0 - apexPointNorm.y) * renderSize.height
                let carryX = lastPointNorm.x * renderSize.width; let carryY = (1.0 - lastPointNorm.y) * renderSize.height; let isTooClose = hypot(apexX - carryX, apexY - carryY) < (renderSize.width * 0.15)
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
                        gradientColors: [UIColor(red: 0.16, green: 0.38, blue: 0.64, alpha: 0.90).cgColor, UIColor(red: 0.08, green: 0.20, blue: 0.38, alpha: 0.95).cgColor],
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
                        gradientColors: [UIColor(red: 0.10, green: 0.25, blue: 0.45, alpha: 0.85).cgColor, UIColor(red: 0.05, green: 0.12, blue: 0.25, alpha: 0.90).cgColor],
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
                        gradientColors: [UIColor(red: 0.12, green: 0.42, blue: 0.22, alpha: 0.90).cgColor, UIColor(red: 0.05, green: 0.22, blue: 0.10, alpha: 0.95).cgColor],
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
                
                let outURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "_import_composite.mp4")
                guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality) else {
                    finishExportCleanup()
                    return
                }
                export.videoComposition = videoComp
                do {
                    try await export.export(to: outURL, as: .mp4)
                    self.saveToPhotos(url: outURL) { [weak self] saved, failureMessage in
                        if saved {
                            try? FileManager.default.removeItem(at: outURL)
                            DispatchQueue.main.async {
                                self?.hintText = "動画をカメラロールに保存しました！"
                            }
                        } else {
                            let preserved = CameraManager.preserveFileIfNonEmpty(
                                at: outURL,
                                recoveryDirectory: self?.recoveryDirectoryURL
                            )
                            DispatchQueue.main.async {
                                guard let self else { return }
                                self.refreshRecoveredVideos()
                                let base = failureMessage ?? "保存に失敗しました"
                                if preserved != nil {
                                    self.hintText = "\(base)（未保存一覧から再保存できます）"
                                } else {
                                    self.hintText = base
                                }
                            }
                        }
                        finishExportCleanup()
                    }
                } catch {
                    try? FileManager.default.removeItem(at: outURL)
                    finishExportCleanup()
                    DispatchQueue.main.async { self.hintText = "動画の合成に失敗しました" }
                }
            } catch {
                finishExportCleanup()
                DispatchQueue.main.async { self.hintText = "保存処理エラー" }
            }
        }
    }
    
    private func createStyledBubbleLayer(text: String, gradientColors: [CGColor], renderSize: CGSize) -> CALayer {
        let fontSize = renderSize.height * 0.026; let systemFont = UIFont.systemFont(ofSize: fontSize, weight: .bold)
        let roundedFont: UIFont = { if let descriptor = systemFont.fontDescriptor.withDesign(.rounded) { return UIFont(descriptor: descriptor, size: fontSize) } else { return systemFont } }()
        let attributes: [NSAttributedString.Key: Any] = [.font: roundedFont]; let textSize = (text as NSString).size(withAttributes: attributes)
        let bubbleWidth = textSize.width + 24; let bubbleHeight = textSize.height + 16
        let container = CALayer(); container.bounds = CGRect(x: 0, y: 0, width: bubbleWidth, height: bubbleHeight)
        let bg = CAGradientLayer(); bg.frame = container.bounds; bg.colors = gradientColors; bg.cornerRadius = 8; bg.startPoint = CGPoint(x: 0, y: 0); bg.endPoint = CGPoint(x: 1, y: 1); container.addSublayer(bg)
        let textLayer = CATextLayer(); textLayer.string = text; textLayer.font = roundedFont; textLayer.fontSize = fontSize; textLayer.foregroundColor = UIColor.white.cgColor; textLayer.alignmentMode = .center; textLayer.contentsScale = 2.0
        textLayer.frame = CGRect(x: 0, y: (bubbleHeight - textSize.height) / 2.0, width: bubbleWidth, height: textSize.height); container.addSublayer(textLayer)
        return container
    }
    
    private func addAnimationToLayer(_ layer: CALayer, beginTime: Double) {
        layer.opacity = 0.0; let anim = CABasicAnimation(keyPath: "opacity"); anim.fromValue = 0.0; anim.toValue = 1.0; anim.duration = 0.15; anim.beginTime = AVCoreAnimationBeginTimeAtZero + beginTime; anim.isRemovedOnCompletion = false; anim.fillMode = .both; layer.add(anim, forKey: "show")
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

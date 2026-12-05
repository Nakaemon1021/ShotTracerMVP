import AVFoundation
import Vision
import CoreML
import CoreGraphics
import ImageIO
import UIKit
import Photos

fileprivate enum ArrowDirection {
    case left
    case right
    case bottom
    case bottomRight
}

final class CameraManager: NSObject {
    nonisolated enum CaptureQualityPreset: String, CaseIterable, Equatable, Sendable {
        case hd1080p60 = "1080p"
        case uhd4k60 = "4k"

        var displayTitle: String {
            switch self {
            case .hd1080p60:
                return "1080p / 60fps（標準・低発熱）"
            case .uhd4k60:
                return "4K / 60fps（高精細・Pro）"
            }
        }

        var preferredWidth: Int32 {
            switch self {
            case .hd1080p60: return 1920
            case .uhd4k60: return 3840
            }
        }
    }

    nonisolated enum MediaPermissionKind: Equatable, Sendable {
        case camera
        case microphone
        case photoLibraryAdd
    }

    nonisolated struct FormatCandidate: Equatable, Sendable {
        let width: Int32
        let height: Int32
        let minFPS: Double
        let maxFPS: Double
        let isBinned: Bool
    }

    let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "camera.session.queue")
    // Vision の状態とフレーム処理はこの直列キューだけで更新する。
    private let visionQueue = DispatchQueue(label: "camera.vision.queue")
    private let videoOutput = AVCaptureVideoDataOutput()
    private let movieOutput = AVCaptureMovieFileOutput()
    private let audioOutput = AVCaptureAudioDataOutput()
    private let audioQueue = DispatchQueue(label: "camera.audio.queue")
    private var audioConnection: AVCaptureConnection?
    private var hasConfiguredAudioPipeline = false
    private var impactSoundTime: CFTimeInterval?

    weak var previewLayer: AVCaptureVideoPreviewLayer?
    private var videoDevice: AVCaptureDevice?

    private var sequenceHandler = VNSequenceRequestHandler()
    private var trackingObservation: VNDetectedObjectObservation?
    private var phase: InternalPhase = .idle
    private nonisolated enum InternalPhase { case idle, searching, preparingRecording, armed, shotTracking }

    private var baselinePoint: CGPoint?
    private var shotStartTime: CFTimeInterval?
    private var shotEndTime: CFTimeInterval?
    private var recordingStartTime: CFTimeInterval?
    private var trackingFrameCounter: Int = 0
    private let maxTrackingFrames: Int = 90
    private var activeTrackingFrames: Int = 0

    private var initialBoxArea: CGFloat = 0.0
    private var initialBoxWidth: CGFloat = 0.0

    nonisolated struct RecoveredVideoItem: Identifiable, Equatable {
        var id: String { url.standardizedFileURL.path }
        let url: URL
        let fileName: String
        let createdAt: Date
        let fileSizeBytes: Int64
    }

    nonisolated struct RecordingCoordinatorState: Equatable {
        var activeRecordingURL: URL?
        var activeRecordingGeneration: UInt64 = 0
        var pendingRecordingGeneration: UInt64?
        var pendingRecordingURL: URL?

        mutating func requestStart(
            generation: UInt64,
            fileURL: URL,
            isMovieOutputRecording: Bool,
            hasPendingCompositeForActive: Bool
        ) -> (shouldBeginImmediately: Bool, shouldStopCurrentRecording: Bool) {
            if activeRecordingURL != nil || isMovieOutputRecording {
                if let existing = pendingRecordingGeneration {
                    if generation >= existing {
                        pendingRecordingGeneration = generation
                        pendingRecordingURL = fileURL
                    }
                } else {
                    pendingRecordingGeneration = generation
                    pendingRecordingURL = fileURL
                }
                let shouldStop = isMovieOutputRecording && !hasPendingCompositeForActive
                return (false, shouldStop)
            }
            pendingRecordingGeneration = nil
            pendingRecordingURL = nil
            return (true, false)
        }

        mutating func markRecordingStarted(url: URL, generation: UInt64) {
            activeRecordingURL = url
            activeRecordingGeneration = generation
        }

        mutating func stopIfNeeded(
            generation: UInt64?,
            isMovieOutputRecording: Bool,
            hasPendingCompositeForActive: Bool
        ) -> Bool {
            if let generation {
                if pendingRecordingGeneration == generation {
                    pendingRecordingGeneration = nil
                    pendingRecordingURL = nil
                }
                guard activeRecordingGeneration > 0,
                      activeRecordingGeneration <= generation else {
                    return false
                }
            } else {
                pendingRecordingGeneration = nil
                pendingRecordingURL = nil
            }
            guard isMovieOutputRecording, !hasPendingCompositeForActive else {
                return false
            }
            return true
        }

        mutating func consumeNextAfterFinish(
            finishedURL: URL
        ) -> (generation: UInt64, fileURL: URL)? {
            if activeRecordingURL == finishedURL {
                activeRecordingURL = nil
            }
            guard let nextGen = pendingRecordingGeneration,
                  let nextURL = pendingRecordingURL else {
                pendingRecordingGeneration = nil
                pendingRecordingURL = nil
                return nil
            }
            pendingRecordingGeneration = nil
            pendingRecordingURL = nil
            return (nextGen, nextURL)
        }
    }

    private struct CompositeData {
        let points: [CGPoint]
        let previewBoundsSize: CGSize
        let delay: Double
        let duration: Double
        let hangTime: Double
        let carry: Double
        let speed: Double
        let launch: Double
        let apex: Double
        let includeMetricsOverlay: Bool
    }
    private var pendingComposites: [URL: CompositeData] = [:]
    private let previewGeometryLock = NSLock()
    private var cachedPreviewBoundsSize: CGSize = .zero
    private var cachedPreviewRotationAngle: CGFloat? = nil
    private var recordingState = RecordingCoordinatorState()
    private var lockGeneration: UInt64 = 0
    private var pendingLockedVisionBox: CGRect?
    private var pendingPlannedRecordingURL: URL?
    private var pendingAutoLockNotification = false
    private var currentArmedRecordingURL: URL?
    private var currentZoomScale: CGFloat = 1.0
    private(set) var currentHorizontalFOVDegrees: Double = 68.0
    private var captureQualityPreset: CaptureQualityPreset = .hd1080p60
    private var currentThermalState: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState
    private var pendingFormatUpdateAfterRecording = false
    private var shouldKeepSessionRunning = false
    private var isSessionInterrupted = false

    private let moveThreshold: CGFloat = 0.006
    private var overThresholdCount: Int = 0
    private let requiredConsecutive: Int = 2

    private let stopMoveThreshold: CGFloat = 0.003
    private var stopStabilityCounter: Int = 0
    private let requiredStopFrames: Int = 25

    private let minConfidence: VNConfidence = 0.30

    nonisolated struct AutoScanBallObservation {
        let label: String
        let confidence: VNConfidence
        let uprightVisionBox: CGRect
    }

    private var stabilityCounter: Int = 0
    private let requiredStabilityFrames = 35
    private var autoScanVisionBox: CGRect?
    private var autoSearchNormalizedViewPoint: CGPoint?
    private var uprightVisionOrientation: CGImagePropertyOrientation = .right
    private var lastAutoCoreMLScanTime = CMTime.invalid
    private var autoCoreMLAcquireInterval = CMTime(value: 1, timescale: 6)
    private var autoCoreMLVerifyInterval = CMTime(value: 1, timescale: 3)
    private let minAutoCoreMLConfidence: VNConfidence = 0.25
    private var autoCoreMLConfirmCount: Int = 0
    private var autoCoreMLMissCount: Int = 0
    private let requiredAutoCoreMLConfirmations = 2
    private let maxAutoCoreMLConsecutiveMisses = 2
    private var didReportMissingCoreMLModel = false

    // B1 & B2: 共有Core MLモデルから生成したVNCoreMLRequestを直列キュー内で再利用
    private lazy var autoScanCoreMLRequest: VNCoreMLRequest? = {
        GolfBallDetectorService.shared.makeReusableRequest()
    }()

    private var lastVisionTimestamp = CMTime.invalid
    private var lastUIUpdateTimestamp = CMTime.invalid
    private var visionBurstUntil = CMTime.invalid
    private var visionFrameInterval = CMTime(value: 1, timescale: 30)
    private let visionBurstDuration = CMTime(value: 3, timescale: 10)
    private let uiFrameInterval = CMTime(value: 1, timescale: 20)
    private var microphoneAvailable = false
    private var notificationObservers: [NSObjectProtocol] = []

    var pointsToDraw: [CGPoint] = []

    var onTrackedPoint: ((CGPoint, CMTime) -> Void)?
    var onShotBegan: (() -> Void)?
    var onShotEnded: (() -> Void)?
    var onTrackingLost: (() -> Void)?
    var onDebugBoundingBox: ((CGRect?) -> Void)?
    var onAutoLockComplete: (() -> Void)?
    var onRecordingPreparing: (() -> Void)?
    var onRecordingReady: (() -> Void)?
    var onRecordingStateChanged: ((Bool) -> Void)?
    var onArmedRecordingAssigned: ((URL) -> Void)?
    var onVideoSaved: (() -> Void)?
    var onVideoSaveFailed: ((String, URL?) -> Void)?
    var onCameraUnavailable: ((String) -> Void)?
    var onPermissionDenied: ((MediaPermissionKind, String) -> Void)?
    var onThermalStateChanged: ((ProcessInfo.ThermalState) -> Void)?
    var onSessionInterruptionChanged: ((Bool, String?) -> Void)?

    override init() {
        super.init()
        setupSystemObservers()
        applyThermalIntervalsOnVisionQueue(for: ProcessInfo.processInfo.thermalState)
    }

    deinit {
        for observer in notificationObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    private func setupSystemObservers() {
        let nc = NotificationCenter.default

        let orientationObs = nc.addObserver(
            forName: UIDevice.orientationDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            DispatchQueue.main.async {
                self?.refreshAutoScanGeometryOnMain()
            }
        }

        let thermalObs = nc.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            let state = ProcessInfo.processInfo.thermalState
            self?.handleThermalStateChanged(state)
        }

        let interruptedObs = nc.addObserver(
            forName: AVCaptureSession.wasInterruptedNotification,
            object: session,
            queue: .main
        ) { [weak self] notification in
            let reasonValue = notification.userInfo?[AVCaptureSessionInterruptionReasonKey] as? Int
            let reason = reasonValue.flatMap(AVCaptureSession.InterruptionReason.init(rawValue:))
            self?.handleSessionInterrupted(reason: reason)
        }

        let interruptionEndedObs = nc.addObserver(
            forName: AVCaptureSession.interruptionEndedNotification,
            object: session,
            queue: .main
        ) { [weak self] _ in
            self?.handleSessionInterruptionEnded()
        }

        let runtimeErrorObs = nc.addObserver(
            forName: AVCaptureSession.runtimeErrorNotification,
            object: session,
            queue: .main
        ) { [weak self] notification in
            let err = notification.userInfo?[AVCaptureSessionErrorKey] as? AVError
            self?.handleSessionRuntimeError(err)
        }

        let backgroundObs = nc.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.pauseForBackground()
        }

        let foregroundObs = nc.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.resumeFromForegroundIfNeeded()
        }

        notificationObservers = [
            orientationObs,
            thermalObs,
            interruptedObs,
            interruptionEndedObs,
            runtimeErrorObs,
            backgroundObs,
            foregroundObs
        ]
    }

    func setPreviewLayer(_ layer: AVCaptureVideoPreviewLayer) {
        self.previewLayer = layer
        refreshAutoScanGeometryOnMain()
    }

    func notifyPreviewLayoutChanged() {
        if Thread.isMainThread {
            refreshAutoScanGeometryOnMain()
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.refreshAutoScanGeometryOnMain()
            }
        }
    }

    func setCaptureQualityPreset(_ preset: CaptureQualityPreset) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            guard self.captureQualityPreset != preset else { return }
            self.captureQualityPreset = preset
            guard let device = self.videoDevice else { return }
            if self.movieOutput.isRecording {
                self.pendingFormatUpdateAfterRecording = true
            } else {
                self.configureVideoFormat(
                    for: device,
                    preset: preset,
                    thermalState: self.currentThermalState
                )
            }
        }
    }

    private func handleThermalStateChanged(_ state: ProcessInfo.ThermalState) {
        AppLogger.info("Thermal state changed to \(state.rawValue)", category: .lifecycle)
        applyThermalIntervalsOnVisionQueue(for: state)
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.currentThermalState = state
            guard let device = self.videoDevice else { return }
            if self.movieOutput.isRecording {
                self.pendingFormatUpdateAfterRecording = true
            } else {
                self.configureVideoFormat(
                    for: device,
                    preset: self.captureQualityPreset,
                    thermalState: state
                )
            }
        }
        DispatchQueue.main.async { [weak self] in
            self?.onThermalStateChanged?(state)
        }
    }

    private func applyThermalIntervalsOnVisionQueue(for state: ProcessInfo.ThermalState) {
        visionQueue.async { [weak self] in
            guard let self else { return }
            switch state {
            case .nominal, .fair:
                self.visionFrameInterval = CMTime(value: 1, timescale: 30)
                self.autoCoreMLAcquireInterval = CMTime(value: 1, timescale: 6)
                self.autoCoreMLVerifyInterval = CMTime(value: 1, timescale: 3)
            case .serious:
                self.visionFrameInterval = CMTime(value: 1, timescale: 15)
                self.autoCoreMLAcquireInterval = CMTime(value: 1, timescale: 3)
                self.autoCoreMLVerifyInterval = CMTime(value: 1, timescale: 2)
            case .critical:
                self.visionFrameInterval = CMTime(value: 1, timescale: 10)
                self.autoCoreMLAcquireInterval = CMTime(value: 1, timescale: 2)
                self.autoCoreMLVerifyInterval = CMTime(value: 1, timescale: 1)
            @unknown default:
                self.visionFrameInterval = CMTime(value: 1, timescale: 15)
                self.autoCoreMLAcquireInterval = CMTime(value: 1, timescale: 3)
                self.autoCoreMLVerifyInterval = CMTime(value: 1, timescale: 2)
            }
        }
    }

    private func handleSessionInterrupted(reason: AVCaptureSession.InterruptionReason?) {
        let message: String
        switch reason {
        case .audioDeviceInUseByAnotherClient:
            message = "通話・他アプリの音声使用により一時停止しました"
        case .videoDeviceInUseByAnotherClient:
            message = "他アプリでカメラが使用中のため一時停止しました"
        case .videoDeviceNotAvailableInBackground:
            message = "バックグラウンド移行のためカメラを一時停止しました"
        case .videoDeviceNotAvailableDueToSystemPressure:
            message = "システム負荷が高いためカメラを一時停止しました"
        default:
            message = "システムの割り込みによりカメラを一時停止しました"
        }
        AppLogger.info("Capture session interrupted: \(message)", category: .lifecycle)
        safelyCancelOrFinalizeActiveTrackingOnInterruption()
        sessionQueue.async { [weak self] in
            self?.isSessionInterrupted = true
        }
        onSessionInterruptionChanged?(true, message)
    }

    private func handleSessionInterruptionEnded() {
        AppLogger.info("Capture session interruption ended", category: .lifecycle)
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.isSessionInterrupted = false
            if self.shouldKeepSessionRunning && !self.session.isRunning {
                self.session.startRunning()
            }
        }
        onSessionInterruptionChanged?(false, nil)
    }

    private func handleSessionRuntimeError(_ error: AVError?) {
        AppLogger.error("Capture session runtime error: \(String(describing: error))", category: .camera)
        safelyCancelOrFinalizeActiveTrackingOnInterruption()
        sessionQueue.async { [weak self] in
            guard let self else { return }
            guard self.shouldKeepSessionRunning, !self.isSessionInterrupted else { return }
            if !self.session.isRunning {
                self.session.startRunning()
            }
        }
    }

    private func safelyCancelOrFinalizeActiveTrackingOnInterruption() {
        visionQueue.async { [weak self] in
            guard let self else { return }
            if self.phase == .shotTracking {
                self.baselinePoint = nil
                DispatchQueue.main.async {
                    self.onShotEnded?()
                }
            } else if self.phase != .idle {
                let generationToCancel = self.lockGeneration
                self.lockGeneration &+= 1
                self.pendingLockedVisionBox = nil
                self.pendingPlannedRecordingURL = nil
                self.pendingAutoLockNotification = false
                self.currentArmedRecordingURL = nil
                self.trackingObservation = nil
                self.phase = .idle
                self.stopRecordingIfNeeded(generation: generationToCancel)
                DispatchQueue.main.async {
                    self.onDebugBoundingBox?(nil)
                }
            }
        }
    }

    func pauseForBackground() {
        safelyCancelOrFinalizeActiveTrackingOnInterruption()
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.movieOutput.isRecording {
                self.movieOutput.stopRecording()
            }
            if self.session.isRunning {
                self.session.stopRunning()
            }
        }
    }

    func resumeFromForegroundIfNeeded() {
        let cameraStatus = AVCaptureDevice.authorizationStatus(for: .video)
        let micStatus = AVCaptureDevice.authorizationStatus(for: .audio)

        if cameraStatus == .authorized {
            visionQueue.async { [weak self] in
                guard let self else { return }
                let micGranted = (micStatus == .authorized)
                self.microphoneAvailable = micGranted
                self.configureIfNeeded()
                if micGranted {
                    self.attachAudioPipelineIfNeeded()
                }
                self.sessionQueue.async {
                    if self.shouldKeepSessionRunning && !self.isSessionInterrupted && !self.session.isRunning {
                        self.session.startRunning()
                    }
                }
            }
        }
    }

    func start() {
        sessionQueue.async { [weak self] in
            self?.shouldKeepSessionRunning = true
        }
        requestPermissions { [weak self] cameraGranted, microphoneGranted in
            guard let self else { return }
            guard cameraGranted else {
                let msg = "カメラへのアクセスが許可されていません。「設定を開く」からカメラを許可してください。"
                DispatchQueue.main.async {
                    self.onPermissionDenied?(.camera, msg)
                    self.onCameraUnavailable?(msg)
                }
                return
            }

            if !microphoneGranted {
                DispatchQueue.main.async {
                    self.onPermissionDenied?(
                        .microphone,
                        "マイクが未許可のため音声なしで映像のみで弾道計測を行います（設定から後から許可できます）。"
                    )
                }
            }

            let initialThermal = ProcessInfo.processInfo.thermalState
            DispatchQueue.main.async {
                self.onThermalStateChanged?(initialThermal)
            }

            self.visionQueue.async {
                self.microphoneAvailable = microphoneGranted
                self.configureIfNeeded()
                if microphoneGranted {
                    self.attachAudioPipelineIfNeeded()
                }
                self.sessionQueue.async {
                    if self.shouldKeepSessionRunning && !self.session.isRunning {
                        self.session.startRunning()
                    }
                }
            }
        }
    }

    private func requestPermissions(
        completion: @escaping (Bool, Bool) -> Void
    ) {
        let videoStatus = AVCaptureDevice.authorizationStatus(for: .video)
        let resolveAudio: (Bool) -> Void = { cameraGranted in
            guard cameraGranted else {
                completion(false, false)
                return
            }
            let audioStatus = AVCaptureDevice.authorizationStatus(for: .audio)
            switch audioStatus {
            case .authorized:
                completion(true, true)
            case .notDetermined:
                AVCaptureDevice.requestAccess(for: .audio) { micGranted in
                    completion(true, micGranted)
                }
            case .denied, .restricted:
                // A3: マイク拒否時でも映像のみで計測を継続する
                completion(true, false)
            @unknown default:
                completion(true, false)
            }
        }

        switch videoStatus {
        case .authorized:
            resolveAudio(true)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { cameraGranted in
                resolveAudio(cameraGranted)
            }
        case .denied, .restricted:
            completion(false, false)
        @unknown default:
            completion(false, false)
        }
    }

    func stop() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.shouldKeepSessionRunning = false
            if self.session.isRunning {
                self.session.stopRunning()
            }
        }
    }

    func setZoom(scale: CGFloat) {
        guard let device = videoDevice else { return }
        sessionQueue.async { [weak self] in
            guard let self else { return }
            do {
                try device.lockForConfiguration()
                let zoomFactor = max(1.0, min(scale, device.activeFormat.videoMaxZoomFactor))
                device.videoZoomFactor = zoomFactor
                device.unlockForConfiguration()
                DispatchQueue.main.async { self.currentZoomScale = zoomFactor }
            } catch {
                AppLogger.error("Zoom configuration error: \(error)", category: .camera)
            }
        }
    }

    nonisolated private static func makeTemporaryRecordingURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".mp4")
    }

    private func beginRecordingOnSessionQueue(generation: UInt64, fileURL: URL) {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        guard !movieOutput.isRecording else { return }
        guard session.isRunning,
              let connection = movieOutput.connection(with: .video),
              connection.isEnabled,
              connection.isActive else {
            DispatchQueue.main.async { [weak self] in
                self?.onVideoSaveFailed?("カメラ録画を開始できませんでした", fileURL)
                self?.onRecordingStateChanged?(false)
            }
            visionQueue.async { [weak self] in
                guard let self, self.lockGeneration == generation else { return }
                self.pendingLockedVisionBox = nil
                self.pendingPlannedRecordingURL = nil
                self.pendingAutoLockNotification = false
                self.phase = .idle
            }
            return
        }
        let rotationAngle = getCurrentVideoRotationAngle()
        if connection.isVideoRotationAngleSupported(rotationAngle) {
            connection.videoRotationAngle = rotationAngle
        }
        recordingState.markRecordingStarted(url: fileURL, generation: generation)
        movieOutput.startRecording(to: fileURL, recordingDelegate: self)
    }

    private func startRecording(forGeneration generation: UInt64, fileURL: URL) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            let hasPendingComp: Bool = {
                guard let currentURL = self.recordingState.activeRecordingURL else { return false }
                return self.pendingComposites[currentURL] != nil
            }()
            let decision = self.recordingState.requestStart(
                generation: generation,
                fileURL: fileURL,
                isMovieOutputRecording: self.movieOutput.isRecording,
                hasPendingCompositeForActive: hasPendingComp
            )
            if decision.shouldBeginImmediately {
                self.beginRecordingOnSessionQueue(generation: generation, fileURL: fileURL)
            } else if decision.shouldStopCurrentRecording {
                self.movieOutput.stopRecording()
            }
        }
    }

    func stopRecordingWithMetrics(
        points: [CGPoint],
        carry: Double,
        speed: Double,
        launch: Double,
        apex: Double,
        hangTime: Double = 4.5,
        includeMetricsOverlay: Bool = true
    ) {
        let capturedPreviewSize: CGSize = {
            if Thread.isMainThread,
               let bounds = previewLayer?.bounds,
               bounds.width > 0 && bounds.height > 0 {
                return bounds.size
            }
            previewGeometryLock.lock()
            defer { previewGeometryLock.unlock() }
            return cachedPreviewBoundsSize
        }()

        visionQueue.async { [weak self] in
            guard let self, self.phase != .idle else { return }
            let targetURL = self.currentArmedRecordingURL
            let fallbackPlannedURL = self.pendingPlannedRecordingURL
            self.currentArmedRecordingURL = nil
            self.pendingPlannedRecordingURL = nil
            self.shotEndTime = CACurrentMediaTime()
            self.phase = .idle

            let rStart = self.recordingStartTime ?? CACurrentMediaTime()
            let sStart = self.shotStartTime ?? CACurrentMediaTime()
            let sEnd = self.shotEndTime ?? CACurrentMediaTime()
            let compData = CompositeData(
                points: points,
                previewBoundsSize: capturedPreviewSize,
                delay: max(0, sStart - rStart),
                duration: max(0.1, sEnd - sStart),
                hangTime: max(2.2, min(6.2, hangTime)),
                carry: carry,
                speed: speed,
                launch: launch,
                apex: apex,
                includeMetricsOverlay: includeMetricsOverlay
            )

            self.sessionQueue.async { [weak self] in
                guard let self else { return }
                guard let targetURL else {
                    DispatchQueue.main.async {
                        self.onVideoSaveFailed?("録画準備が完了していないため動画を保存できませんでした", fallbackPlannedURL)
                        self.onRecordingStateChanged?(false)
                    }
                    return
                }

                if self.recordingState.activeRecordingURL == targetURL {
                    self.pendingComposites[targetURL] = compData
                    let postRoll = min(4.6, max(3.2, compData.hangTime * 0.85))
                    self.sessionQueue.asyncAfter(deadline: .now() + postRoll) { [weak self] in
                        guard let self else { return }
                        if self.movieOutput.isRecording,
                           self.recordingState.activeRecordingURL == targetURL {
                            self.movieOutput.stopRecording()
                        }
                    }
                } else if Self.fileSize(at: targetURL) > 0 {
                    self.compositeTracerAndSave(rawURL: targetURL, compData: compData)
                } else {
                    DispatchQueue.main.async {
                        self.onVideoSaveFailed?("録画が中断されたため動画を保存できませんでした", targetURL)
                        self.onRecordingStateChanged?(false)
                    }
                }
            }
        }
    }

    private func getCurrentVideoRotationAngle() -> CGFloat {
        previewGeometryLock.lock()
        let cachedAngle = cachedPreviewRotationAngle
        let cachedBounds = cachedPreviewBoundsSize
        previewGeometryLock.unlock()

        if let angle = cachedAngle,
           [0, 90, 180, 270].contains(Int(angle.rounded())) {
            return CGFloat(Int(angle.rounded()))
        }
        switch UIDevice.current.orientation {
        case .landscapeLeft: return 0
        case .landscapeRight: return 180
        case .portraitUpsideDown: return 270
        case .portrait: return 90
        default:
            if cachedBounds.width > 0 && cachedBounds.height > 0 {
                return cachedBounds.height >= cachedBounds.width ? 90 : 0
            }
            return 90
        }
    }

    nonisolated static func videoNormalizedPoints(
        fromViewNormalizedPoints points: [CGPoint],
        previewBoundsSize: CGSize,
        renderSize: CGSize
    ) -> [CGPoint] {
        guard previewBoundsSize.width > 0,
              previewBoundsSize.height > 0,
              renderSize.width > 0,
              renderSize.height > 0 else {
            return points
        }

        let scale = max(
            previewBoundsSize.width / renderSize.width,
            previewBoundsSize.height / renderSize.height
        )
        let displayedWidth = renderSize.width * scale
        let displayedHeight = renderSize.height * scale
        let cropX = max(0.0, (displayedWidth - previewBoundsSize.width) * 0.5)
        let cropY = max(0.0, (displayedHeight - previewBoundsSize.height) * 0.5)

        return points.map { pt in
            let viewX = pt.x * previewBoundsSize.width
            let viewY = pt.y * previewBoundsSize.height
            let videoX = (viewX + cropX) / displayedWidth
            let videoY = (viewY + cropY) / displayedHeight
            return CGPoint(
                x: min(max(videoX, -0.15), 1.15),
                y: min(max(videoY, -0.15), 1.15)
            )
        }
    }

    func processExternalBuffer(_ pixelBuffer: CVPixelBuffer, orientation: CGImagePropertyOrientation, time: CMTime) {
        dispatchPrecondition(condition: .onQueue(visionQueue))
        if self.phase == .armed, self.microphoneAvailable {
            if let channels = self.audioConnection?.audioChannels {
                for channel in channels {
                    if channel.peakHoldLevel > -3.0 {
                        self.impactSoundTime = CACurrentMediaTime()
                        if !visionBurstUntil.isValid ||
                            CMTimeCompare(time, visionBurstUntil) > 0 {
                            self.visionBurstUntil = CMTimeAdd(
                                time,
                                self.visionBurstDuration
                            )
                        }
                    }
                }
            }
        }
        let isVisionBurstActive =
            visionBurstUntil.isValid &&
            CMTimeCompare(time, visionBurstUntil) <= 0
        guard isVisionBurstActive ||
                lastVisionTimestamp == .invalid ||
                CMTimeCompare(
                    CMTimeSubtract(time, lastVisionTimestamp),
                    visionFrameInterval
                ) >= 0 else {
            return
        }
        lastVisionTimestamp = time
        if self.phase == .searching {
            self.runAutoDetectionScan(on: pixelBuffer, timestamp: time)
        } else if self.phase == .preparingRecording {
            return
        } else if self.trackingObservation != nil {
            self.performVisionTracking(pixelBuffer: pixelBuffer, orientation: orientation, timestamp: time)
        }
    }

    nonisolated static func isGolfBallLabel(_ identifier: String) -> Bool {
        let normalized = identifier
            .lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: " ", with: "_")
            .replacingOccurrences(of: "-", with: "_")
        return normalized == "golf_ball"
    }

    nonisolated static func sensorVisionRect(
        fromUprightVisionRect uprightRect: CGRect,
        uprightOrientation: CGImagePropertyOrientation
    ) -> CGRect {
        let corner1 = MeasurementViewModel.rawBufferPoint(
            fromVisionPoint: CGPoint(x: uprightRect.minX, y: uprightRect.minY),
            orientation: uprightOrientation
        )
        let corner2 = MeasurementViewModel.rawBufferPoint(
            fromVisionPoint: CGPoint(x: uprightRect.maxX, y: uprightRect.maxY),
            orientation: uprightOrientation
        )
        let minRawX = min(corner1.x, corner2.x)
        let maxRawX = max(corner1.x, corner2.x)
        let minRawY = min(corner1.y, corner2.y)
        let maxRawY = max(corner1.y, corner2.y)

        return CGRect(
            x: minRawX,
            y: 1.0 - maxRawY,
            width: maxRawX - minRawX,
            height: maxRawY - minRawY
        ).standardized
    }

    nonisolated static func uprightVisionPoint(
        fromRawBufferPoint rawPoint: CGPoint,
        orientation: CGImagePropertyOrientation
    ) -> CGPoint {
        let rx = rawPoint.x
        let ry = rawPoint.y
        let dx: CGFloat
        let dy: CGFloat
        switch orientation {
        case .up:
            dx = rx
            dy = ry
        case .down:
            dx = 1.0 - rx
            dy = 1.0 - ry
        case .right:
            dx = 1.0 - ry
            dy = rx
        case .left:
            dx = ry
            dy = 1.0 - rx
        case .upMirrored:
            dx = 1.0 - rx
            dy = ry
        case .downMirrored:
            dx = rx
            dy = 1.0 - ry
        case .leftMirrored:
            dx = ry
            dy = rx
        case .rightMirrored:
            dx = 1.0 - ry
            dy = 1.0 - rx
        }
        return CGPoint(x: dx, y: 1.0 - dy)
    }

    nonisolated static func uprightVisionRect(
        fromSensorVisionRect sensorRect: CGRect,
        uprightOrientation: CGImagePropertyOrientation
    ) -> CGRect {
        let standardized = sensorRect.standardized
        let rawCorner1 = CGPoint(x: standardized.minX, y: 1.0 - standardized.maxY)
        let rawCorner2 = CGPoint(x: standardized.maxX, y: 1.0 - standardized.minY)
        let upright1 = uprightVisionPoint(
            fromRawBufferPoint: rawCorner1,
            orientation: uprightOrientation
        )
        let upright2 = uprightVisionPoint(
            fromRawBufferPoint: rawCorner2,
            orientation: uprightOrientation
        )
        let minVX = min(upright1.x, upright2.x)
        let maxVX = max(upright1.x, upright2.x)
        let minVY = min(upright1.y, upright2.y)
        let maxVY = max(upright1.y, upright2.y)
        return CGRect(
            x: minVX,
            y: minVY,
            width: maxVX - minVX,
            height: maxVY - minVY
        ).standardized
    }

    nonisolated static func trackingSeedBox(forDetectedSensorBox box: CGRect) -> CGRect {
        let width = max(0.036, min(0.14, box.width * 1.35))
        let height = max(0.036 * (16.0 / 9.0), min(0.20, box.height * 1.35))
        return CGRect(
            x: box.midX - width / 2.0,
            y: box.midY - height / 2.0,
            width: width,
            height: height
        ).intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
    }

    nonisolated static func selectAutoScanGolfBallCandidate(
        from observations: [AutoScanBallObservation],
        uprightOrientation: CGImagePropertyOrientation,
        acceptedSensorBox: CGRect,
        minConfidence: VNConfidence = 0.25
    ) -> (sensorBox: CGRect, confidence: VNConfidence)? {
        var best: (sensorBox: CGRect, confidence: VNConfidence)?
        for obs in observations {
            guard isGolfBallLabel(obs.label),
                  obs.confidence >= minConfidence else {
                continue
            }
            let sensorBox = sensorVisionRect(
                fromUprightVisionRect: obs.uprightVisionBox,
                uprightOrientation: uprightOrientation
            )
            let center = CGPoint(x: sensorBox.midX, y: sensorBox.midY)
            guard acceptedSensorBox.contains(center) else {
                continue
            }
            if best == nil || obs.confidence > best!.confidence {
                best = (sensorBox, obs.confidence)
            }
        }
        return best
    }

    private static func uprightCGImageOrientation(
        for layer: AVCaptureVideoPreviewLayer?
    ) -> CGImagePropertyOrientation {
        if let connection = layer?.connection {
            let angle = ((Int(connection.videoRotationAngle.rounded()) % 360) + 360) % 360
            switch angle {
            case 0: return .up
            case 90: return .right
            case 180: return .down
            case 270: return .left
            default: break
            }
        }

        switch UIDevice.current.orientation {
        case .landscapeLeft: return .up
        case .landscapeRight: return .down
        case .portraitUpsideDown: return .left
        default: return .right
        }
    }

    private func computeAutoScanSensorBox(
        for viewPoint: CGPoint,
        layer: AVCaptureVideoPreviewLayer?
    ) -> CGRect {
        let unitBounds = CGRect(x: 0, y: 0, width: 1, height: 1)
        guard let layer,
              layer.bounds.width > 0,
              layer.bounds.height > 0 else {
            return CGRect(
                x: viewPoint.x - 0.08,
                y: (1.0 - viewPoint.y) - 0.12,
                width: 0.16,
                height: 0.24
            ).intersection(unitBounds)
        }

        let side = max(layer.bounds.width * 0.16, min(layer.bounds.width, layer.bounds.height) * 0.22)
        let centerPixel = CGPoint(
            x: viewPoint.x * layer.bounds.width,
            y: viewPoint.y * layer.bounds.height
        )
        let topLeftPixel = CGPoint(
            x: centerPixel.x - side / 2.0,
            y: centerPixel.y - side / 2.0
        )
        let bottomRightPixel = CGPoint(
            x: centerPixel.x + side / 2.0,
            y: centerPixel.y + side / 2.0
        )
        let devA = layer.captureDevicePointConverted(fromLayerPoint: topLeftPixel)
        let devB = layer.captureDevicePointConverted(fromLayerPoint: bottomRightPixel)
        let minDevX = min(devA.x, devB.x)
        let maxDevX = max(devA.x, devB.x)
        let minDevY = min(devA.y, devB.y)
        let maxDevY = max(devA.y, devB.y)

        return CGRect(
            x: minDevX,
            y: 1.0 - maxDevY,
            width: maxDevX - minDevX,
            height: maxDevY - minDevY
        ).intersection(unitBounds)
    }

    private func refreshAutoScanGeometryOnMain() {
        let boundsSize = previewLayer?.bounds.size ?? .zero
        let previewAngle: CGFloat? = {
            guard let connection = previewLayer?.connection else { return nil }
            if #available(iOS 17.0, *) {
                return connection.videoRotationAngle
            }
            return nil
        }()
        previewGeometryLock.lock()
        if boundsSize.width > 0 && boundsSize.height > 0 {
            cachedPreviewBoundsSize = boundsSize
        }
        if let previewAngle {
            cachedPreviewRotationAngle = previewAngle
        }
        previewGeometryLock.unlock()

        let uprightOrientation = Self.uprightCGImageOrientation(for: previewLayer)
        let updatedScanBox = autoSearchNormalizedViewPoint.map {
            computeAutoScanSensorBox(for: $0, layer: previewLayer)
        }
        visionQueue.async { [weak self] in
            guard let self else { return }
            self.uprightVisionOrientation = uprightOrientation
            if let updatedScanBox, self.phase == .searching {
                self.autoScanVisionBox = updatedScanBox
            }
        }
    }

    private func shouldRunAutoCoreML(at timestamp: CMTime, interval: CMTime) -> Bool {
        guard lastAutoCoreMLScanTime.isValid else { return true }
        return CMTimeCompare(CMTimeSubtract(timestamp, lastAutoCoreMLScanTime), interval) >= 0
    }

    private func resetAutoScanCandidate() {
        trackingObservation = nil
        stabilityCounter = 0
        baselinePoint = nil
        autoCoreMLConfirmCount = 0
        autoCoreMLMissCount = 0
        DispatchQueue.main.async { [weak self] in
            self?.onDebugBoundingBox?(nil)
        }
    }

    private func detectGolfBallForAutoScan(
        in pixelBuffer: CVPixelBuffer,
        acceptedSensorBox: CGRect
    ) -> (sensorBox: CGRect, confidence: VNConfidence)? {
        guard let request = autoScanCoreMLRequest else {
            if !didReportMissingCoreMLModel {
                didReportMissingCoreMLModel = true
                DispatchQueue.main.async { [weak self] in
                    self?.onCameraUnavailable?(
                        "自動検出モデルを読み込めませんでした。ボールをタップしてください。"
                    )
                }
            }
            return nil
        }

        let fullFrameROI = CGRect(x: 0, y: 0, width: 1, height: 1)
        let targetUprightBox = Self.uprightVisionRect(
            fromSensorVisionRect: acceptedSensorBox,
            uprightOrientation: uprightVisionOrientation
        )
        let orientedSize = GolfBallDetectorService.orientedImageSize(
            for: pixelBuffer,
            orientation: uprightVisionOrientation
        )
        let activeROI = GolfBallDetectorService.crop640RegionOfInterest(
            around: targetUprightBox,
            orientedImageSize: orientedSize
        )
        request.regionOfInterest = activeROI
        defer { request.regionOfInterest = fullFrameROI }

        do {
            try VNImageRequestHandler(
                cvPixelBuffer: pixelBuffer,
                orientation: uprightVisionOrientation
            ).perform([request])
        } catch {
            AppLogger.error("Auto-scan Core ML request failed: \(error)", category: .vision)
            return nil
        }

        let rawResults = request.results as? [VNRecognizedObjectObservation] ?? []
        var mappedObservations: [AutoScanBallObservation] = []
        mappedObservations.reserveCapacity(rawResults.count)

        for obs in rawResults {
            if let ballLabel = obs.labels.first(where: { Self.isGolfBallLabel($0.identifier) }) {
                let uprightBox = GolfBallDetectorService.unnormalizeBoundingBox(
                    obs.boundingBox,
                    fromRegionOfInterest: activeROI
                )
                mappedObservations.append(
                    AutoScanBallObservation(
                        label: ballLabel.identifier,
                        confidence: ballLabel.confidence,
                        uprightVisionBox: uprightBox
                    )
                )
            }
        }

        return Self.selectAutoScanGolfBallCandidate(
            from: mappedObservations,
            uprightOrientation: uprightVisionOrientation,
            acceptedSensorBox: acceptedSensorBox,
            minConfidence: minAutoCoreMLConfidence
        )
    }

    private func runAutoDetectionScan(on pixelBuffer: CVPixelBuffer, timestamp: CMTime) {
        guard let scanBox = autoScanVisionBox else { return }

        if self.trackingObservation == nil {
            guard shouldRunAutoCoreML(at: timestamp, interval: autoCoreMLAcquireInterval) else {
                return
            }
            lastAutoCoreMLScanTime = timestamp

            guard let detected = detectGolfBallForAutoScan(
                in: pixelBuffer,
                acceptedSensorBox: scanBox
            ) else {
                autoCoreMLConfirmCount = 0
                return
            }

            autoCoreMLConfirmCount = 1
            autoCoreMLMissCount = 0
            let seedBox = Self.trackingSeedBox(forDetectedSensorBox: detected.sensorBox)
            self.trackingObservation = VNDetectedObjectObservation(boundingBox: seedBox)
            self.sequenceHandler = VNSequenceRequestHandler()
            self.stabilityCounter = 0
            self.baselinePoint = nil
            publishDebugBoxIfNeeded(seedBox, timestamp: timestamp)
            return
        }

        if shouldRunAutoCoreML(at: timestamp, interval: autoCoreMLVerifyInterval) {
            lastAutoCoreMLScanTime = timestamp
            let expandedScanBox = scanBox
                .insetBy(dx: -0.02, dy: -0.02)
                .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
            let verifyRegion: CGRect
            if let currentBox = trackingObservation?.boundingBox {
                verifyRegion = currentBox
                    .insetBy(dx: -0.04, dy: -0.04)
                    .union(expandedScanBox)
                    .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
            } else {
                verifyRegion = expandedScanBox
            }

            if let detected = detectGolfBallForAutoScan(
                in: pixelBuffer,
                acceptedSensorBox: verifyRegion
            ), expandedScanBox.contains(
                CGPoint(x: detected.sensorBox.midX, y: detected.sensorBox.midY)
            ) {
                autoCoreMLConfirmCount += 1
                autoCoreMLMissCount = 0
            } else {
                autoCoreMLMissCount += 1
                if autoCoreMLMissCount >= maxAutoCoreMLConsecutiveMisses {
                    resetAutoScanCandidate()
                    return
                }
            }
        }

        self.performVisionTracking(
            pixelBuffer: pixelBuffer,
            orientation: .up,
            timestamp: timestamp
        )
    }

    func startAutoDetection(atNormalizedViewPoint viewPoint: CGPoint) {
        autoSearchNormalizedViewPoint = viewPoint
        let uprightOrientation = Self.uprightCGImageOrientation(for: previewLayer)
        let scanBox = computeAutoScanSensorBox(for: viewPoint, layer: previewLayer)

        visionQueue.async { [weak self] in
            guard let self else { return }
            let generationToCancel = self.lockGeneration
            self.lockGeneration &+= 1
            self.pendingLockedVisionBox = nil
            self.pendingPlannedRecordingURL = nil
            self.pendingAutoLockNotification = false
            self.currentArmedRecordingURL = nil
            self.uprightVisionOrientation = uprightOrientation
            self.autoScanVisionBox = scanBox
            self.phase = .searching
            self.stabilityCounter = 0
            self.baselinePoint = nil
            self.trackingObservation = nil
            self.lastVisionTimestamp = .invalid
            self.lastAutoCoreMLScanTime = .invalid
            self.autoCoreMLConfirmCount = 0
            self.autoCoreMLMissCount = 0
            self.didReportMissingCoreMLModel = false
            self.visionBurstUntil = .invalid
            self.stopRecordingIfNeeded(generation: generationToCancel)
        }
    }

    @discardableResult
    func armTracking(atPixelPoint viewPoint: CGPoint) -> URL? {
        guard let layer = previewLayer else { return nil }
        let plannedURL = Self.makeTemporaryRecordingURL()
        let devicePoint = layer.captureDevicePointConverted(fromLayerPoint: viewPoint)
        let visionCenter = CGPoint(x: devicePoint.x, y: 1.0 - devicePoint.y)
        let boxWidth: CGFloat = 0.05
        let boxHeight: CGFloat = boxWidth * (16.0 / 9.0)
        let visionBBox = CGRect(x: visionCenter.x - boxWidth/2, y: visionCenter.y - boxHeight/2, width: boxWidth, height: boxHeight)
        visionQueue.async { [weak self] in
            self?.lockOn(visionBBox: visionBBox, isAutoLock: false, recordingURL: plannedURL)
        }
        return plannedURL
    }

    private func lockOn(visionBBox: CGRect, isAutoLock: Bool = false, recordingURL: URL? = nil) {
        lockGeneration &+= 1
        let generation = lockGeneration
        let targetRecordingURL = recordingURL ?? Self.makeTemporaryRecordingURL()
        pendingLockedVisionBox = visionBBox
        pendingPlannedRecordingURL = targetRecordingURL
        pendingAutoLockNotification = isAutoLock
        currentArmedRecordingURL = nil
        trackingObservation = nil
        sequenceHandler = VNSequenceRequestHandler()
        visionBurstUntil = .invalid
        lastAutoCoreMLScanTime = .invalid
        autoCoreMLConfirmCount = 0
        autoCoreMLMissCount = 0
        phase = .preparingRecording
        baselinePoint = nil
        shotStartTime = nil
        shotEndTime = nil
        impactSoundTime = nil
        overThresholdCount = 0
        trackingFrameCounter = 0
        activeTrackingFrames = 0

        self.initialBoxWidth = visionBBox.width
        self.initialBoxArea = visionBBox.width * visionBBox.height

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.onArmedRecordingAssigned?(targetRecordingURL)
            if let layer = self.previewLayer {
                let viewNormRect = self.rectNormalizedInView(fromVisionBBox: visionBBox, layer: layer)
                self.onDebugBoundingBox?(viewNormRect)
            }
            self.onRecordingPreparing?()
        }
        startRecording(forGeneration: generation, fileURL: targetRecordingURL)
        AppLogger.debug("録画準備を開始しました (PREPARING_RECORDING, gen: \(generation))", category: .camera)
    }

    func stopTracking() {
        autoSearchNormalizedViewPoint = nil
        visionQueue.async { [weak self] in
            guard let self else { return }
            let generationToCancel = self.lockGeneration
            self.lockGeneration &+= 1
            self.pendingLockedVisionBox = nil
            self.pendingPlannedRecordingURL = nil
            self.pendingAutoLockNotification = false
            self.currentArmedRecordingURL = nil
            self.trackingObservation = nil
            self.lastAutoCoreMLScanTime = .invalid
            self.autoCoreMLConfirmCount = 0
            self.autoCoreMLMissCount = 0
            self.phase = .idle
            self.stopRecordingIfNeeded(generation: generationToCancel)
            DispatchQueue.main.async { self.onDebugBoundingBox?(nil) }
        }
    }

    func stopRecordingIfNeeded(generation: UInt64?) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            let hasPendingComp: Bool = {
                guard let currentURL = self.recordingState.activeRecordingURL else { return false }
                return self.pendingComposites[currentURL] != nil
            }()
            let shouldStop = self.recordingState.stopIfNeeded(
                generation: generation,
                isMovieOutputRecording: self.movieOutput.isRecording,
                hasPendingCompositeForActive: hasPendingComp
            )
            if shouldStop {
                self.movieOutput.stopRecording()
            }
        }
    }

    func simulateActiveAndPendingRecordingForTesting(
        activeURL: URL,
        activeGeneration: UInt64,
        newReservationURL: URL,
        newReservationGeneration: UInt64
    ) {
        sessionQueue.sync {
            recordingState.markRecordingStarted(url: activeURL, generation: activeGeneration)
            _ = recordingState.requestStart(
                generation: newReservationGeneration,
                fileURL: newReservationURL,
                isMovieOutputRecording: true,
                hasPendingCompositeForActive: false
            )
        }
    }

    func recordingStateSnapshotForTesting() -> RecordingCoordinatorState {
        sessionQueue.sync { recordingState }
    }

    private func attachAudioPipelineIfNeeded() {
        sessionQueue.sync {
            guard !hasConfiguredAudioPipeline, microphoneAvailable else { return }
            guard let audioDevice = AVCaptureDevice.default(for: .audio),
                  let audioInput = try? AVCaptureDeviceInput(device: audioDevice) else {
                return
            }
            session.beginConfiguration()
            if session.canAddInput(audioInput) {
                session.addInput(audioInput)
            }
            audioOutput.setSampleBufferDelegate(self, queue: audioQueue)
            if session.canAddOutput(audioOutput) {
                session.addOutput(audioOutput)
                audioConnection = audioOutput.connection(with: .audio)
            }
            session.commitConfiguration()
            hasConfiguredAudioPipeline = true
        }
    }

    private func configureIfNeeded() {
        sessionQueue.sync {
            guard session.inputs.isEmpty else { return }
            session.beginConfiguration()
            if session.canSetSessionPreset(.inputPriority) { session.sessionPreset = .inputPriority }
            guard let videoDevice = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
                  let videoInput = try? AVCaptureDeviceInput(device: videoDevice) else {
                session.commitConfiguration()
                DispatchQueue.main.async {
                    self.onCameraUnavailable?("利用可能な背面カメラを初期化できませんでした。")
                }
                return
            }
            if session.canAddInput(videoInput) { session.addInput(videoInput) }
            self.videoDevice = videoDevice

            if microphoneAvailable,
               let audioDevice = AVCaptureDevice.default(for: .audio),
               let audioInput = try? AVCaptureDeviceInput(device: audioDevice) {
                if session.canAddInput(audioInput) { session.addInput(audioInput) }
                audioOutput.setSampleBufferDelegate(self, queue: audioQueue)
                if session.canAddOutput(audioOutput) {
                    session.addOutput(audioOutput)
                    self.audioConnection = audioOutput.connection(with: .audio)
                }
                hasConfiguredAudioPipeline = true
            }

            videoOutput.alwaysDiscardsLateVideoFrames = true
            videoOutput.setSampleBufferDelegate(self, queue: visionQueue)
            guard session.canAddOutput(videoOutput) else {
                session.commitConfiguration()
                DispatchQueue.main.async {
                    self.onCameraUnavailable?("カメラ映像の出力を構成できませんでした。")
                }
                return
            }
            session.addOutput(videoOutput)
            if session.canAddOutput(movieOutput) { session.addOutput(movieOutput) }
            session.commitConfiguration()

            self.configureVideoFormat(
                for: videoDevice,
                preset: self.captureQualityPreset,
                thermalState: self.currentThermalState
            )
            self.setZoom(scale: self.currentZoomScale)
        }
    }

    // B3 & B4: 1080p/60fpsを標準とし、Pro選択時のみ4K/60fps、高温時(.serious/.critical)は自動で1080p/30fpsへ段階降格
    nonisolated static func selectPreferredFormatIndex(
        candidates: [FormatCandidate],
        preset: CaptureQualityPreset,
        thermalState: ProcessInfo.ThermalState
    ) -> (index: Int, targetFPS: Double)? {
        guard !candidates.isEmpty else { return nil }

        let isThermallyConstrained = (thermalState == .serious || thermalState == .critical)
        let desiredWidth: Int32 = isThermallyConstrained ? 1920 : preset.preferredWidth
        let desiredFPS: Double = isThermallyConstrained ? 30.0 : 60.0

        func bestMatch(targetWidth: Int32, minRequiredFPS: Double) -> (Int, Double)? {
            var bestIdx: Int?
            var bestCandidate: FormatCandidate?
            for (idx, c) in candidates.enumerated() {
                guard c.width == targetWidth,
                      c.minFPS <= minRequiredFPS,
                      c.maxFPS >= minRequiredFPS else {
                    continue
                }
                if let currentBest = bestCandidate {
                    // 非ビニング優先、かつ無駄に高すぎないmaxFPS（発熱抑制）を優先
                    if currentBest.isBinned && !c.isBinned {
                        bestIdx = idx
                        bestCandidate = c
                    } else if currentBest.isBinned == c.isBinned && c.maxFPS < currentBest.maxFPS {
                        bestIdx = idx
                        bestCandidate = c
                    }
                } else {
                    bestIdx = idx
                    bestCandidate = c
                }
            }
            if let bestIdx {
                return (bestIdx, minRequiredFPS)
            }
            return nil
        }

        if let exact = bestMatch(targetWidth: desiredWidth, minRequiredFPS: desiredFPS) {
            return exact
        }
        if desiredWidth != 1920, let hdFallback = bestMatch(targetWidth: 1920, minRequiredFPS: desiredFPS) {
            return hdFallback
        }
        if desiredFPS > 30.0, let fps30AtDesired = bestMatch(targetWidth: desiredWidth, minRequiredFPS: 30.0) {
            return fps30AtDesired
        }
        if let fps30HD = bestMatch(targetWidth: 1920, minRequiredFPS: 30.0) {
            return fps30HD
        }

        // 最終フォールバック: 最も1080pに近いフォーマットの最大フレームレート（上限desiredFPS）
        var fallbackIdx = 0
        var bestDistance = Int64.max
        for (idx, c) in candidates.enumerated() {
            let dist = abs(Int64(c.width) - 1920)
            if dist < bestDistance {
                bestDistance = dist
                fallbackIdx = idx
            }
        }
        let chosen = candidates[fallbackIdx]
        let clampedFPS = min(desiredFPS, max(chosen.minFPS, chosen.maxFPS))
        return (fallbackIdx, clampedFPS)
    }

    private func configureVideoFormat(
        for device: AVCaptureDevice,
        preset: CaptureQualityPreset,
        thermalState: ProcessInfo.ThermalState
    ) {
        var flattened: [(format: AVCaptureDevice.Format, candidate: FormatCandidate)] = []
        for format in device.formats {
            let mediaSubType = CMFormatDescriptionGetMediaSubType(format.formatDescription)
            guard mediaSubType == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
                  mediaSubType == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange else {
                continue
            }
            let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            for range in format.videoSupportedFrameRateRanges {
                flattened.append((
                    format: format,
                    candidate: FormatCandidate(
                        width: dims.width,
                        height: dims.height,
                        minFPS: range.minFrameRate,
                        maxFPS: range.maxFrameRate,
                        isBinned: format.isVideoBinned
                    )
                ))
            }
        }

        guard let selection = Self.selectPreferredFormatIndex(
            candidates: flattened.map(\.candidate),
            preset: preset,
            thermalState: thermalState
        ) else {
            return
        }

        let chosenFormat = flattened[selection.index].format
        let chosenFPS = selection.targetFPS
        let dims = CMVideoFormatDescriptionGetDimensions(chosenFormat.formatDescription)

        do {
            try device.lockForConfiguration()
            device.activeFormat = chosenFormat
            let fpsScale = CMTimeScale(max(1, Int32(chosenFPS.rounded())))
            let frameDuration = CMTime(value: 1, timescale: fpsScale)
            device.activeVideoMinFrameDuration = frameDuration
            device.activeVideoMaxFrameDuration = frameDuration
            let clampedZoom = max(1.0, min(currentZoomScale, device.activeFormat.videoMaxZoomFactor))
            device.videoZoomFactor = clampedZoom
            device.unlockForConfiguration()

            let fov = Double(device.activeFormat.videoFieldOfView)
            DispatchQueue.main.async { [weak self] in
                if fov > 10.0 {
                    self?.currentHorizontalFOVDegrees = fov
                }
                self?.currentZoomScale = clampedZoom
            }
            AppLogger.info(
                "Configured camera format \(dims.width)x\(dims.height) @ \(Int(chosenFPS))fps (preset: \(preset.rawValue), thermal: \(thermalState.rawValue))",
                category: .camera
            )
        } catch {
            AppLogger.error("Failed to configure camera format: \(error)", category: .camera)
            DispatchQueue.main.async { [weak self] in
                self?.onCameraUnavailable?("カメラフレームレートを設定できませんでした。")
            }
        }
    }

    private func performVisionTracking(
        pixelBuffer: CVPixelBuffer,
        orientation: CGImagePropertyOrientation,
        timestamp: CMTime
    ) {
        guard let currentObs = trackingObservation else { return }
        let request = VNTrackObjectRequest(detectedObjectObservation: currentObs)
        request.trackingLevel = .accurate
        do {
            try sequenceHandler.perform([request], on: pixelBuffer, orientation: orientation)
        } catch {
            handleLost()
            return
        }
        guard let result = request.results?.first as? VNDetectedObjectObservation,
              result.confidence >= self.minConfidence else {
            activeTrackingFrames = 0
            if self.phase != .searching {
                DispatchQueue.main.async { self.onDebugBoundingBox?(nil) }
                self.handleLost()
            } else {
                self.resetAutoScanCandidate()
            }
            return
        }
        let visionBBox = result.boundingBox

        if self.phase == .shotTracking {
            let expandedBox = visionBBox.insetBy(dx: -0.03, dy: -0.03)
            self.trackingObservation = VNDetectedObjectObservation(boundingBox: expandedBox)
        } else {
            self.trackingObservation = result
        }

        activeTrackingFrames += 1

        let centerPoint = CGPoint(x: visionBBox.midX, y: 1.0 - visionBBox.midY)
        publishDebugBoxIfNeeded(visionBBox, timestamp: timestamp)

        if self.phase == .searching {
            let aspectRatio = visionBBox.width / max(visionBBox.height, .leastNonzeroMagnitude)
            let widthRatio = visionBBox.width
            let outsideScanArea: Bool
            if let scanBox = autoScanVisionBox {
                outsideScanArea = !scanBox
                    .insetBy(dx: -0.03, dy: -0.03)
                    .contains(CGPoint(x: visionBBox.midX, y: visionBBox.midY))
            } else {
                outsideScanArea = false
            }
            if aspectRatio < 0.4 || aspectRatio > 2.2 || widthRatio < 0.02 || widthRatio > 0.25 || outsideScanArea {
                self.resetAutoScanCandidate()
                return
            }
            self.checkStability(p: centerPoint, visionBBox: visionBBox)
        } else {
            self.processPointUpdate(p: centerPoint, currentBBox: visionBBox, timestamp: timestamp)
        }
    }

    private func publishDebugBoxIfNeeded(_ visionBBox: CGRect, timestamp: CMTime) {
        guard lastUIUpdateTimestamp == .invalid ||
                CMTimeCompare(CMTimeSubtract(timestamp, lastUIUpdateTimestamp), uiFrameInterval) >= 0 else {
            return
        }
        lastUIUpdateTimestamp = timestamp
        DispatchQueue.main.async { [weak self] in
            guard let self, let layer = self.previewLayer else { return }
            self.onDebugBoundingBox?(self.rectNormalizedInView(fromVisionBBox: visionBBox, layer: layer))
        }
    }

    private func publishTrackedPoint(
        visionBBox: CGRect,
        fallbackPoint: CGPoint,
        timestamp: CMTime
    ) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let point: CGPoint
            if let layer = self.previewLayer {
                let rect = self.rectNormalizedInView(
                    fromVisionBBox: visionBBox,
                    layer: layer
                )
                point = CGPoint(x: rect.midX, y: rect.midY)
            } else {
                point = fallbackPoint
            }
            self.onTrackedPoint?(point, timestamp)
        }
    }

    private func checkStability(p: CGPoint, visionBBox: CGRect) {
        if let base = baselinePoint {
            if hypot(p.x - base.x, p.y - base.y) < 0.01 {
                stabilityCounter += 1
                if stabilityCounter > requiredStabilityFrames {
                    guard autoCoreMLConfirmCount >= requiredAutoCoreMLConfirmations else {
                        stabilityCounter = requiredStabilityFrames
                        return
                    }
                    stabilityCounter = 0
                    self.lockOn(visionBBox: visionBBox, isAutoLock: true)
                }
            } else { stabilityCounter = 0; baselinePoint = p }
        } else { baselinePoint = p }
    }

    private func processPointUpdate(p: CGPoint, currentBBox: CGRect, timestamp: CMTime) {
        switch self.phase {
        case .shotTracking:
            if let lastPt = baselinePoint {
                let movedUp = p.y < lastPt.y
                let notTooSideways = abs(p.x - lastPt.x) < 0.03
                let enoughMove = abs(p.y - lastPt.y) > 0.003

                if !(movedUp && enoughMove && notTooSideways) {
                    baselinePoint = nil
                    self.onShotEnded?()
                    return
                }
            }

            publishTrackedPoint(
                visionBBox: currentBBox,
                fallbackPoint: p,
                timestamp: timestamp
            )
            trackingFrameCounter += 1
            if trackingFrameCounter >= maxTrackingFrames { baselinePoint = nil; self.onShotEnded?(); return }
            if let base = baselinePoint {
                let dist = hypot(p.x - base.x, p.y - base.y)
                if dist < stopMoveThreshold { stopStabilityCounter += 1 } else { stopStabilityCounter = 0 }
                if stopStabilityCounter >= requiredStopFrames { baselinePoint = nil; self.onShotEnded?(); stopStabilityCounter = 0 }
            }
            baselinePoint = p
        case .armed:
            if baselinePoint == nil { baselinePoint = p }
            else if let base = baselinePoint {
                let currentArea = currentBBox.width * currentBBox.height
                let areaRatio = currentArea / (self.initialBoxArea > 0 ? self.initialBoxArea : 1.0)
                let widthRatio = currentBBox.width / (self.initialBoxWidth > 0 ? self.initialBoxWidth : 1.0)
                let isClubApproaching = areaRatio > 1.35 || widthRatio > 1.30
                let dist = hypot(p.x - base.x, p.y - base.y)
                let moved = dist > moveThreshold
                let heardImpact = (impactSoundTime != nil && (CACurrentMediaTime() - impactSoundTime! < 0.5))
                let isJustAddressing = isClubApproaching && (dist < 0.012 && !heardImpact)
                let isStableTracking = self.activeTrackingFrames >= 10

                AppLogger.debug(
                    "[CameraManager ARMED] dist:\(String(format: "%.4f", dist)) | over:\(overThresholdCount) | impact:\(heardImpact)",
                    category: .vision
                )

                if moved && !isJustAddressing && isStableTracking { overThresholdCount += 1 } else { overThresholdCount = 0 }

                if (overThresholdCount >= requiredConsecutive || (moved && heardImpact)) && !isJustAddressing && isStableTracking {
                    if self.microphoneAvailable && !heardImpact {
                        AppLogger.debug("大きな動きを検知しましたがインパクト音がないため待機します。", category: .vision)
                        overThresholdCount = 0
                    } else {
                        AppLogger.info("ボールの移動を確認しショット確定", category: .vision)
                        phase = .shotTracking
                        if !visionBurstUntil.isValid ||
                            CMTimeCompare(timestamp, visionBurstUntil) > 0 {
                            visionBurstUntil = CMTimeAdd(
                                timestamp,
                                visionBurstDuration
                            )
                        }
                        trackingFrameCounter = 0
                        shotStartTime = impactSoundTime ?? CACurrentMediaTime()
                        DispatchQueue.main.async { [weak self] in
                            self?.onShotBegan?()
                        }
                        publishTrackedPoint(
                            visionBBox: currentBBox,
                            fallbackPoint: p,
                            timestamp: timestamp
                        )
                        stopStabilityCounter = 0
                    }
                }
            }
            baselinePoint = p
        default: break
        }
    }

    private func rectNormalizedInView(fromVisionBBox visionBBox: CGRect, layer: AVCaptureVideoPreviewLayer) -> CGRect {
        guard layer.bounds.width > 0, layer.bounds.height > 0 else {
            return .zero
        }
        let topLeftDevice = CGPoint(x: visionBBox.minX, y: 1.0 - visionBBox.maxY)
        let bottomRightDevice = CGPoint(x: visionBBox.maxX, y: 1.0 - visionBBox.minY)
        let topLeftView = layer.layerPointConverted(fromCaptureDevicePoint: topLeftDevice)
        let bottomRightView = layer.layerPointConverted(fromCaptureDevicePoint: bottomRightDevice)
        let rawRect = CGRect(
            x: topLeftView.x / layer.bounds.width,
            y: topLeftView.y / layer.bounds.height,
            width: (bottomRightView.x - topLeftView.x) / layer.bounds.width,
            height: (bottomRightView.y - topLeftView.y) / layer.bounds.height
        )
        return rawRect.standardized
    }

    private func handleLost() {
        if self.phase == .shotTracking { self.onShotEnded?() }
        else { trackingObservation = nil; self.onTrackingLost?() }
    }
}

// MARK: - Video Compositor with Rounded System Font & Centered Text Alignment
extension CameraManager: AVCaptureFileOutputRecordingDelegate {
    nonisolated static func fileSize(at url: URL) -> Int64 {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber else {
            return 0
        }
        return size.int64Value
    }

    nonisolated static func defaultRecoveryDirectoryURL() -> URL? {
        FileManager.default
            .urls(for: .documentDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("RecoveredVideos", isDirectory: true)
    }

    nonisolated static func listRecoveredVideos(
        in recoveryDirectory: URL? = nil
    ) -> [RecoveredVideoItem] {
        let fm = FileManager.default
        guard let dir = recoveryDirectory ?? defaultRecoveryDirectoryURL(),
              fm.fileExists(atPath: dir.path),
              let urls = try? fm.contentsOfDirectory(
                  at: dir,
                  includingPropertiesForKeys: [.creationDateKey, .contentModificationDateKey, .fileSizeKey],
                  options: [.skipsHiddenFiles]
              ) else {
            return []
        }

        let allowedExtensions: Set<String> = ["mp4", "mov", "m4v"]
        var items: [RecoveredVideoItem] = []
        for url in urls {
            guard allowedExtensions.contains(url.pathExtension.lowercased()) else { continue }
            let size = fileSize(at: url)
            guard size > 0 else { continue }
            let values = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
            let created = values?.creationDate ?? values?.contentModificationDate ?? Date.distantPast
            items.append(
                RecoveredVideoItem(
                    url: url,
                    fileName: url.lastPathComponent,
                    createdAt: created,
                    fileSizeBytes: size
                )
            )
        }
        return items.sorted {
            if $0.createdAt != $1.createdAt {
                return $0.createdAt > $1.createdAt
            }
            return $0.fileName > $1.fileName
        }
    }

    @discardableResult
    nonisolated static func preserveFileIfNonEmpty(
        at sourceURL: URL,
        recoveryDirectory: URL? = nil
    ) -> URL? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: sourceURL.path),
              fileSize(at: sourceURL) > 0 else {
            return nil
        }
        guard let recoveryDir = recoveryDirectory ?? defaultRecoveryDirectoryURL() else {
            return nil
        }
        do {
            try fm.createDirectory(at: recoveryDir, withIntermediateDirectories: true)
            if sourceURL.standardizedFileURL.deletingLastPathComponent() == recoveryDir.standardizedFileURL {
                return fileSize(at: sourceURL) > 0 ? sourceURL : nil
            }
            let timestamp = Int(Date().timeIntervalSince1970)
            let uniqueTag = UUID().uuidString.prefix(6)
            let destURL = recoveryDir.appendingPathComponent(
                "recovered_\(timestamp)_\(uniqueTag)_\(sourceURL.lastPathComponent)"
            )
            do {
                try fm.moveItem(at: sourceURL, to: destURL)
            } catch {
                try fm.copyItem(at: sourceURL, to: destURL)
                if fileSize(at: destURL) > 0 {
                    try? fm.removeItem(at: sourceURL)
                }
            }
            guard fm.fileExists(atPath: destURL.path),
                  fileSize(at: destURL) > 0 else {
                return nil
            }
            AppLogger.info("未保存動画を保護しました: \(destURL.path)", category: .export)
            return destURL
        } catch {
            AppLogger.error("動画退避失敗: \(sourceURL.path) error: \(error)", category: .export)
            return nil
        }
    }

    private func handleSaveOrCompositionFailure(
        message: String,
        recordingURL: URL,
        recoverableURL: URL,
        fallbackRecoverableURL: URL? = nil,
        tempURLToCleanIfPreserved: URL? = nil
    ) {
        var preserved = Self.preserveFileIfNonEmpty(at: recoverableURL)
        if preserved == nil, let fallback = fallbackRecoverableURL {
            preserved = Self.preserveFileIfNonEmpty(at: fallback)
        }
        if preserved != nil,
           let cleanURL = tempURLToCleanIfPreserved,
           cleanURL.standardizedFileURL != preserved?.standardizedFileURL,
           cleanURL.standardizedFileURL != recoverableURL.standardizedFileURL {
            try? FileManager.default.removeItem(at: cleanURL)
        }
        let suffix = preserved != nil ? "（動画をアプリ内に保護しました。未保存一覧から再保存できます）" : ""
        DispatchQueue.main.async { [weak self] in
            self?.onVideoSaveFailed?("\(message)\(suffix)", recordingURL)
        }
    }

    func fileOutput(
        _ output: AVCaptureFileOutput,
        didStartRecordingTo fileURL: URL,
        from connections: [AVCaptureConnection]
    ) {
        let startedAt = CACurrentMediaTime()
        sessionQueue.async { [weak self] in
            guard let self else { return }
            guard self.recordingState.activeRecordingURL == fileURL else {
                return
            }
            let generation = self.recordingState.activeRecordingGeneration
            if let pendingGen = self.recordingState.pendingRecordingGeneration,
               pendingGen != generation {
                if self.movieOutput.isRecording {
                    self.movieOutput.stopRecording()
                }
                return
            }
            self.visionQueue.async { [weak self] in
                guard let self else { return }
                guard self.lockGeneration == generation,
                      self.phase == .preparingRecording,
                      let lockedBox = self.pendingLockedVisionBox else {
                    self.stopRecordingIfNeeded(generation: generation)
                    return
                }
                self.trackingObservation = VNDetectedObjectObservation(boundingBox: lockedBox)
                self.sequenceHandler = VNSequenceRequestHandler()
                self.recordingStartTime = startedAt
                self.currentArmedRecordingURL = fileURL
                self.baselinePoint = nil
                self.overThresholdCount = 0
                self.activeTrackingFrames = 0
                self.impactSoundTime = nil
                self.phase = .armed
                let shouldNotifyAutoLock = self.pendingAutoLockNotification
                self.pendingAutoLockNotification = false
                AppLogger.debug("ボールをロックオン＆録画開始しました (ARMED, gen: \(generation))", category: .camera)
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.onArmedRecordingAssigned?(fileURL)
                    self.onRecordingStateChanged?(true)
                    if shouldNotifyAutoLock {
                        self.onAutoLockComplete?()
                        UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
                    } else {
                        self.onRecordingReady?()
                    }
                }
            }
        }
    }

    func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo outputFileURL: URL, from connections: [AVCaptureConnection], error: Error?) {
        sessionQueue.async { [weak self] in
            guard let self else {
                _ = Self.preserveFileIfNonEmpty(at: outputFileURL)
                return
            }
            let compData = self.pendingComposites.removeValue(forKey: outputFileURL)
            let nextPending = self.recordingState.consumeNextAfterFinish(finishedURL: outputFileURL)

            if self.pendingFormatUpdateAfterRecording, let device = self.videoDevice {
                self.pendingFormatUpdateAfterRecording = false
                self.configureVideoFormat(
                    for: device,
                    preset: self.captureQualityPreset,
                    thermalState: self.currentThermalState
                )
            }

            if let nextPending {
                self.beginRecordingOnSessionQueue(
                    generation: nextPending.generation,
                    fileURL: nextPending.fileURL
                )
            } else {
                DispatchQueue.main.async {
                    self.onRecordingStateChanged?(false)
                }
            }

            if let error {
                let successfullyFinished =
                    ((error as NSError).userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool) ?? false
                if successfullyFinished, let compData {
                    self.compositeTracerAndSave(rawURL: outputFileURL, compData: compData)
                } else if compData != nil || nextPending == nil {
                    self.visionQueue.async { [weak self] in
                        guard let self else { return }
                        let matchesCurrent =
                            self.currentArmedRecordingURL == outputFileURL ||
                            self.pendingPlannedRecordingURL == outputFileURL
                        if self.currentArmedRecordingURL == outputFileURL {
                            self.currentArmedRecordingURL = nil
                        }
                        if self.pendingPlannedRecordingURL == outputFileURL {
                            self.pendingPlannedRecordingURL = nil
                        }
                        if matchesCurrent && (self.phase == .preparingRecording || self.phase == .armed) {
                            self.phase = .idle
                        }
                    }
                    self.handleSaveOrCompositionFailure(
                        message: "録画エラーが発生しました",
                        recordingURL: outputFileURL,
                        recoverableURL: outputFileURL
                    )
                } else if Self.fileSize(at: outputFileURL) == 0 {
                    try? FileManager.default.removeItem(at: outputFileURL)
                } else {
                    _ = Self.preserveFileIfNonEmpty(at: outputFileURL)
                }
                return
            }

            if let compData {
                self.compositeTracerAndSave(rawURL: outputFileURL, compData: compData)
            } else {
                try? FileManager.default.removeItem(at: outputFileURL)
            }
        }
    }

    private func compositeTracerAndSave(rawURL: URL, compData: CompositeData) {
        Task { [weak self] in
            guard let self else {
                _ = Self.preserveFileIfNonEmpty(at: rawURL)
                return
            }
            let asset = AVURLAsset(url: rawURL)
            var outURL: URL?
            do {
                guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
                    self.handleSaveOrCompositionFailure(
                        message: "動画トラックの読み込みに失敗しました",
                        recordingURL: rawURL,
                        recoverableURL: rawURL
                    )
                    return
                }
                let size = try await videoTrack.load(.naturalSize); let transform = try await videoTrack.load(.preferredTransform); let timeRange = try await videoTrack.load(.timeRange)
                let transformedRect = CGRect(origin: .zero, size: size).applying(transform)
                let renderSize = CGSize(width: abs(transformedRect.width), height: abs(transformedRect.height))
                let normalizedTransform = transform.concatenating(
                    CGAffineTransform(
                        translationX: -transformedRect.minX,
                        y: -transformedRect.minY
                    )
                )
                let mappedPoints = Self.videoNormalizedPoints(
                    fromViewNormalizedPoints: compData.points,
                    previewBoundsSize: compData.previewBoundsSize,
                    renderSize: renderSize
                )
                let composition = AVMutableComposition()
                guard let compVideoTrack = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                    self.handleSaveOrCompositionFailure(
                        message: "動画の合成準備に失敗しました",
                        recordingURL: rawURL,
                        recoverableURL: rawURL
                    )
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

                let apexIndex = TaperedTracerRibbon.apexIndex(in: mappedPoints)
                let assetDurationSeconds = max(0.5, CMTimeGetSeconds(timeRange.duration))
                let remainingAfterShot = max(0.6, assetDurationSeconds - compData.delay)
                let endHoldBuffer = min(0.65, max(0.20, remainingAfterShot * 0.22))
                let availableFlightWindow = max(0.55, remainingAfterShot - endHoldBuffer)
                let targetFlightDuration = compData.carry < 6.0
                    ? max(0.45, min(0.8, compData.carry * 0.12))
                    : max(2.6, min(5.4, compData.hangTime * 0.90))
                let animDuration = min(targetFlightDuration, availableFlightWindow)
                var climbDuration = animDuration * 0.36
                var dropBubbleFraction = 0.78

                if mappedPoints.count > 1 {
                    let ribbonBuild = TaperedTracerRibbon.buildCoreAnimationLayers(
                        normalizedPoints: mappedPoints,
                        renderSize: renderSize,
                        beginTime: compData.delay,
                        totalDuration: animDuration
                    )
                    climbDuration = ribbonBuild.climbDuration
                    dropBubbleFraction = ribbonBuild.dropBubbleTimeFraction
                    overlayLayer.addSublayer(ribbonBuild.layer)
                }

                let apexPointNorm = mappedPoints.indices.contains(apexIndex) ? mappedPoints[apexIndex] : CGPoint(x: 0.5, y: 0.4)
                let lastPointNorm = mappedPoints.last ?? CGPoint(x: 0.6, y: 0.6)
                let apexX = apexPointNorm.x * renderSize.width; let apexY = (1.0 - apexPointNorm.y) * renderSize.height
                let carryX = lastPointNorm.x * renderSize.width; let carryY = (1.0 - lastPointNorm.y) * renderSize.height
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

                if compData.includeMetricsOverlay && compData.carry > 0 {
                    let text = MeasurementViewModel.apexText(apexFeet: compData.apex)
                    let bubble = self.createStyledBubbleLayer(text: text, gradientColors: [UIColor(red: 0.16, green: 0.38, blue: 0.64, alpha: 0.90).cgColor, UIColor(red: 0.08, green: 0.20, blue: 0.38, alpha: 0.95).cgColor], arrow: isTooClose ? .bottomRight : .right, renderSize: renderSize)
                    let finalX = isTooClose ? (apexX - bubble.bounds.width - 20) : (apexX - bubble.bounds.width - 15)
                    let finalY = isTooClose ? (apexY + 50) : (apexY + 20)
                    bubble.position = clampCenter(
                        CGPoint(x: finalX + bubble.bounds.width/2, y: finalY + bubble.bounds.height/2),
                        bubble.bounds.size
                    )

                    let apexShowTime = compData.delay + climbDuration
                    self.addAnimationToLayer(bubble, beginTime: apexShowTime); overlayLayer.addSublayer(bubble)

                    let speedText = MeasurementViewModel.speedAndLaunchText(
                        speedMS: compData.speed,
                        launchDeg: compData.launch
                    )
                    let speedBubble = self.createStyledBubbleLayer(text: speedText, gradientColors: [UIColor(red: 0.10, green: 0.25, blue: 0.45, alpha: 0.85).cgColor, UIColor(red: 0.05, green: 0.12, blue: 0.25, alpha: 0.90).cgColor], arrow: .left, renderSize: renderSize)
                    let firstPt = mappedPoints.first ?? CGPoint(x:0.5, y:0.8); let startX = firstPt.x * renderSize.width; let startY = (1.0 - firstPt.y) * renderSize.height
                    speedBubble.position = clampCenter(
                        CGPoint(x: startX + 15 + speedBubble.bounds.width/2, y: startY - 30 + speedBubble.bounds.height/2),
                        speedBubble.bounds.size
                    )

                    self.addAnimationToLayer(speedBubble, beginTime: compData.delay + 0.08); overlayLayer.addSublayer(speedBubble)

                    let carryText = MeasurementViewModel.carryText(carryYards: compData.carry)
                    let carryBubble = self.createStyledBubbleLayer(text: carryText, gradientColors: [UIColor(red: 0.12, green: 0.42, blue: 0.22, alpha: 0.90).cgColor, UIColor(red: 0.05, green: 0.22, blue: 0.10, alpha: 0.95).cgColor], arrow: isTooClose ? .left : .bottom, renderSize: renderSize)
                    let carryFinalX = isTooClose ? (carryX + 15) : (carryX - carryBubble.bounds.width * 0.5); let carryFinalY = isTooClose ? (carryY - carryBubble.bounds.height * 0.5) : (carryY + 30)
                    carryBubble.position = clampCenter(
                        CGPoint(x: carryFinalX + carryBubble.bounds.width/2, y: carryFinalY + carryBubble.bounds.height/2),
                        carryBubble.bounds.size
                    )

                    let carryShowTime = compData.delay + (animDuration * dropBubbleFraction)
                    self.addAnimationToLayer(carryBubble, beginTime: carryShowTime); overlayLayer.addSublayer(carryBubble)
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

                let exportURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "_composite.mp4")
                outURL = exportURL
                guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality) else {
                    self.handleSaveOrCompositionFailure(
                        message: "動画エクスポートの初期化に失敗しました",
                        recordingURL: rawURL,
                        recoverableURL: rawURL
                    )
                    return
                }
                export.videoComposition = videoComp
                do {
                    try await export.export(to: exportURL, as: .mp4)
                    self.saveToPhotos(compositeURL: exportURL, rawURL: rawURL)
                } catch {
                    try? FileManager.default.removeItem(at: exportURL)
                    self.handleSaveOrCompositionFailure(
                        message: "動画の合成に失敗しました",
                        recordingURL: rawURL,
                        recoverableURL: rawURL
                    )
                }
            } catch {
                if let outURL {
                    try? FileManager.default.removeItem(at: outURL)
                }
                self.handleSaveOrCompositionFailure(
                    message: "動画の合成中にエラーが発生しました",
                    recordingURL: rawURL,
                    recoverableURL: rawURL
                )
            }
        }
    }

    private func createStyledBubbleLayer(text: String, gradientColors: [CGColor], arrow: ArrowDirection, renderSize: CGSize) -> CALayer {
        let fontSize = min(renderSize.width, renderSize.height) * 0.026
        let systemFont = UIFont.systemFont(ofSize: fontSize, weight: .bold)
        let roundedFont: UIFont
        if let descriptor = systemFont.fontDescriptor.withDesign(.rounded) { roundedFont = UIFont(descriptor: descriptor, size: fontSize) } else { roundedFont = systemFont }
        let attributes: [NSAttributedString.Key: Any] = [.font: roundedFont]
        let textSize = (text as NSString).size(withAttributes: attributes)

        let horizontalPadding: CGFloat = 24
        let verticalPadding: CGFloat = 16
        let bubbleWidth = textSize.width + horizontalPadding
        let bubbleHeight = textSize.height + verticalPadding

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
        textLayer.frame = CGRect(x: 0, y: (bubbleHeight - textSize.height) / 2.0, width: bubbleWidth, height: textSize.height)
        container.addSublayer(textLayer)

        let arrowLayer = CAShapeLayer()
        let arrowPath = UIBezierPath()
        let arrowSize: CGFloat = 12
        switch arrow {
        case .left:
            arrowPath.move(to: CGPoint(x: 0, y: 5)); arrowPath.addLine(to: CGPoint(x: -arrowSize, y: bubbleHeight/2)); arrowPath.addLine(to: CGPoint(x: 0, y: bubbleHeight-5))
            arrowLayer.frame = CGRect(x: 0, y: 0, width: arrowSize, height: bubbleHeight)
        case .right:
            arrowPath.move(to: CGPoint(x: 0, y: 5)); arrowPath.addLine(to: CGPoint(x: arrowSize, y: bubbleHeight/2)); arrowPath.addLine(to: CGPoint(x: 0, y: bubbleHeight-5))
            arrowLayer.frame = CGRect(x: bubbleWidth, y: 0, width: arrowSize, height: bubbleHeight)
        case .bottom:
            arrowPath.move(to: CGPoint(x: 5, y: 0)); arrowPath.addLine(to: CGPoint(x: bubbleWidth/2, y: -arrowSize)); arrowPath.addLine(to: CGPoint(x: bubbleWidth-5, y: 0))
            arrowLayer.frame = CGRect(x: 0, y: 0, width: bubbleWidth, height: arrowSize)
        case .bottomRight:
            arrowPath.move(to: CGPoint(x: bubbleWidth-10, y: 0)); arrowPath.addLine(to: CGPoint(x: bubbleWidth+10, y: -arrowSize)); arrowPath.addLine(to: CGPoint(x: bubbleWidth, y: 10))
            arrowLayer.frame = CGRect(x: 0, y: 0, width: bubbleWidth, height: bubbleHeight)
        }
        arrowPath.close(); arrowLayer.path = arrowPath.cgPath; arrowLayer.fillColor = gradientColors.first; container.addSublayer(arrowLayer)
        return container
    }

    private func addAnimationToLayer(_ layer: CALayer, beginTime: Double) {
        layer.opacity = 0.0; let anim = CABasicAnimation(keyPath: "opacity"); anim.fromValue = 0.0; anim.toValue = 1.0; anim.duration = 0.15; anim.beginTime = AVCoreAnimationBeginTimeAtZero + beginTime; anim.isRemovedOnCompletion = false; anim.fillMode = .both; layer.add(anim, forKey: "show")
    }

    private func saveToPhotos(compositeURL: URL, rawURL: URL) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { [weak self] status in
            guard let self else {
                _ = Self.preserveFileIfNonEmpty(at: compositeURL) ?? Self.preserveFileIfNonEmpty(at: rawURL)
                return
            }
            guard status == .authorized || status == .limited else {
                DispatchQueue.main.async {
                    self.onPermissionDenied?(
                        .photoLibraryAdd,
                        "写真への保存が未許可です。「設定を開く」で写真への追加を許可した後、未保存一覧から再保存できます。"
                    )
                }
                self.handleSaveOrCompositionFailure(
                    message: "写真への保存権限がありません",
                    recordingURL: rawURL,
                    recoverableURL: compositeURL,
                    fallbackRecoverableURL: rawURL,
                    tempURLToCleanIfPreserved: rawURL
                )
                return
            }
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: compositeURL)
            }) { [weak self] saved, _ in
                guard let self else {
                    if !saved {
                        _ = Self.preserveFileIfNonEmpty(at: compositeURL) ?? Self.preserveFileIfNonEmpty(at: rawURL)
                    }
                    return
                }
                if saved {
                    try? FileManager.default.removeItem(at: compositeURL)
                    try? FileManager.default.removeItem(at: rawURL)
                    DispatchQueue.main.async { self.onVideoSaved?() }
                } else {
                    self.handleSaveOrCompositionFailure(
                        message: "写真への保存に失敗しました",
                        recordingURL: rawURL,
                        recoverableURL: compositeURL,
                        fallbackRecoverableURL: rawURL,
                        tempURLToCleanIfPreserved: rawURL
                    )
                }
            }
        }
    }
}

extension CameraManager: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput buffer: CMSampleBuffer, from conn: AVCaptureConnection) {
        if output == self.videoOutput {
            let timestamp = CMSampleBufferGetPresentationTimeStamp(buffer)
            guard let pix = CMSampleBufferGetImageBuffer(buffer) else { return }
            processExternalBuffer(pix, orientation: .up, time: timestamp)
        }
    }
}

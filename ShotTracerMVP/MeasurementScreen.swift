import SwiftUI
import UIKit
import PhotosUI
import AVFoundation
import CoreTransferable
import UniformTypeIdentifiers

struct ImportedVideoFile: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in
            let fileExtension = received.file.pathExtension.isEmpty
                ? "mov"
                : received.file.pathExtension
            let destinationURL = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString)
                .appendingPathExtension(fileExtension)

            try FileManager.default.copyItem(
                at: received.file,
                to: destinationURL
            )

            return ImportedVideoFile(url: destinationURL)
        }
    }
}

struct MeasurementScreen: View {
    nonisolated struct ScreenLayoutMetrics: Equatable, Sendable {
        var size: CGSize = .zero
        var safeAreaTop: CGFloat = 0
    }

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @EnvironmentObject private var entitlement: EntitlementManager
    @AppStorage("hasAcceptedEstimationDisclaimer") private var hasAcceptedEstimationDisclaimer = false
    @StateObject private var vm = MeasurementViewModel()
    @State private var selectedItem: PhotosPickerItem?
    @State private var isScreenVisible = false
    @State private var showRecoveredVideosSheet = false
    @State private var showPaywallSheet = false
    @State private var showSettingsSheet = false
    @State private var showDisclaimerSheet = false
    @State private var screenLayout = ScreenLayoutMetrics()

    private var isPortraitScreen: Bool {
        if screenLayout.size.width > 0 && screenLayout.size.height > 0 {
            return screenLayout.size.height > screenLayout.size.width
        }
        return verticalSizeClass != .compact
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea() // 全体の背景（ピラーボックスの余白）を黒に
            
            // 映像とグラフィック領域（縦画面はInstagram等に適した全画面、横画面は16:9フィット）
            GeometryReader { mediaScreenGeo in
                let mediaSize = Self.mediaContainerSize(
                    screenSize: mediaScreenGeo.size,
                    thumbnailSize: vm.videoThumbnail?.size
                )

                ZStack {
                // 1. 映像レイヤー
                CameraPreviewView(
                    session: vm.camera.session,
                    onPreviewLayer: { layer in
                        vm.camera.setPreviewLayer(layer)
                    },
                    onLayoutChanged: {
                        vm.camera.notifyPreviewLayoutChanged()
                    }
                )
                
                // 動画モードの時は、サムネイル画像をカメラ映像の「上」に重ねて表示する
                if let thumbnail = vm.videoThumbnail {
                    GeometryReader { geo in
                        Image(uiImage: thumbnail)
                            .resizable()
                            .scaledToFill()
                            .frame(
                                width: geo.size.width,
                                height: geo.size.height
                            )
                            .clipped()
                    }
                }
                
                // 2. タップ領域レイヤー
                GeometryReader { geo in
                    Color.white.opacity(0.001) // 確実にタップを拾うため透過色を指定
                        .contentShape(Rectangle())
                        .onTapGesture(coordinateSpace: .local) { location in
                            if vm.phase == .shotTracking {
                                vm.forceEndAndSave()
                            } else if vm.phase == .armed && vm.isVideoMode {
                                // 解析中の誤タップによる再初期化を防ぐ
                                return
                            } else if vm.isTapEnabled {
                                let normalizedVideoPt: CGPoint?
                                if let thumbnail = vm.videoThumbnail {
                                    normalizedVideoPt = normalizedPointForAspectFillTap(
                                        location: location,
                                        containerSize: geo.size,
                                        imageSize: thumbnail.size
                                    )
                                } else {
                                    normalizedVideoPt = nil
                                }

                                vm.armTracking(
                                    atPixelPoint: location,
                                    in: geo.size,
                                    normalizedVideoPoint: normalizedVideoPt
                                )
                            }
                        }
                }
                
                // 3. グラフィック＆オーバーレイレイヤー
                GeometryReader { geo in
                    let screenW = geo.size.width
                    let screenH = geo.size.height
                    let isPortraitMedia = screenH > screenW
                    let displayTracerPoints = displayNormalizedPoints(
                        vm.tracerPointsNormalized,
                        containerSize: geo.size,
                        thumbnailSize: vm.videoThumbnail?.size
                    )
                    
                    if vm.phase == .searching ||
                        (vm.phase == .waitingForNextBall && displayTracerPoints.count < 2) {
                        TargetGuideOverlay()
                    }
                    
                    // ★ 修正: リセット時に青枠が消えるように、phaseが .armed の時だけ表示するように厳格化
                    if vm.phase == .armed {
                        if let thumbnail = vm.videoThumbnail {
                            if let aim = vm.aimPointNormalized {
                                let displayPoint =
                                    displayPointForAspectFillNormalizedPoint(
                                        normalizedPoint: aim,
                                        containerSize: geo.size,
                                        imageSize: thumbnail.size
                                    )

                                FocusCircleView(
                                    position: displayPoint,
                                    size: max(0.045 * screenW, 28)
                                )
                            }
                        } else {
                            DebugBoundingBoxOverlay(
                                boxNormalized: vm.debugBoundingBoxNormalized
                            )
                        }
                    }

                    let isTimelinePaused =
                        (vm.tracerRevealSchedule == nil) ||
                        !isScreenVisible ||
                        (scenePhase != .active)

                    TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: isTimelinePaused)) { context in
                        let nowRef = context.date.timeIntervalSinceReferenceDate
                        let revealProgress = vm.tracerRevealSchedule?.progress(at: nowRef) ?? 1.0
                        let isScheduleDone = vm.tracerRevealSchedule?.isCompleted(at: nowRef) ?? false

                        ZStack {
                            // リアルタイム遠近テーパー付き3Dレーザー弾道トレーサー
                            TracerOverlayGlow(
                                pointsNormalized: displayTracerPoints,
                                color: vm.tracerColor,
                                opacity: vm.tracerOpacity,
                                width: vm.tracerWidth,
                                glowWidth: vm.tracerGlowWidth,
                                glowOpacity: vm.tracerGlowOpacity,
                                glowBlur: vm.tracerGlowBlur,
                                revealProgress: revealProgress,
                                isSimulatedTrajectory: vm.phase != .shotTracking
                            )

                            // リアルタイムPGAツアーステータステロップ（ON/OFF 切替 ＆ 弾道進行同期）
                            if vm.showMetricsOverlay && vm.metrics.carryYards > 0 && displayTracerPoints.count > 1 {
                                let layout = calculateLayout(points: displayTracerPoints, width: screenW, height: screenH)
                                let clampPos = { (x: CGFloat, y: CGFloat, halfW: CGFloat, halfH: CGFloat) -> CGPoint in
                                    let minX = min(halfW + 8, screenW * 0.5)
                                    let maxX = max(minX, screenW - halfW - 8)
                                    let topSafeMargin: CGFloat = isPortraitMedia ? 112 : halfH
                                    let bottomSafeMargin: CGFloat = isPortraitMedia ? 76 : halfH
                                    let minY = min(max(halfH, topSafeMargin), screenH * 0.5)
                                    let maxY = max(minY, screenH - max(halfH, bottomSafeMargin))
                                    return CGPoint(
                                        x: min(max(x, minX), maxX),
                                        y: min(max(y, minY), maxY)
                                    )
                                }

                                if revealProgress >= 0.06 {
                                    let speedPos = clampPos(layout.startX + 145, layout.startY - 30, 118, 22)
                                    PopupBubbleView(
                                        text: MeasurementViewModel.speedAndLaunchText(
                                            speedMS: vm.metrics.ballSpeedMS,
                                            launchDeg: vm.metrics.launchDeg
                                        ),
                                        gradientColors: [Color(red: 0.10, green: 0.25, blue: 0.45), Color(red: 0.05, green: 0.12, blue: 0.25)],
                                        arrowDirection: .left
                                    )
                                    .position(speedPos)
                                }

                                if revealProgress >= 0.58 {
                                    let apexPos = clampPos(
                                        layout.isTooClose ? (layout.apexX - 60) : (layout.apexX - 50),
                                        layout.isTooClose ? (layout.apexY - 50) : (layout.apexY - 30),
                                        64,
                                        22
                                    )
                                    PopupBubbleView(
                                        text: MeasurementViewModel.apexText(apexFeet: vm.metrics.apexFeet),
                                        gradientColors: [Color(red: 0.16, green: 0.38, blue: 0.64), Color(red: 0.08, green: 0.20, blue: 0.38)],
                                        arrowDirection: layout.isTooClose ? .bottomRight : .right
                                    )
                                    .position(apexPos)
                                }

                                if revealProgress >= 0.90 {
                                    let carryPos = clampPos(
                                        layout.isTooClose ? (layout.carryX + 60) : layout.carryX,
                                        layout.isTooClose ? layout.carryY : (layout.carryY - 45),
                                        68,
                                        22
                                    )
                                    PopupBubbleView(
                                        text: MeasurementViewModel.carryText(carryYards: vm.metrics.carryYards),
                                        gradientColors: [Color(red: 0.12, green: 0.42, blue: 0.22), Color(red: 0.05, green: 0.22, blue: 0.10)],
                                        arrowDirection: layout.isTooClose ? .left : .bottom
                                    )
                                    .position(carryPos)
                                }
                            }
                        }
                        .onChange(of: isScheduleDone) { _, done in
                            if done {
                                vm.completeTracerRevealIfNeeded(at: nowRef)
                            }
                        }
                    }
                }
                }
                .frame(width: mediaSize.width, height: mediaSize.height)
                .clipped()
                .position(
                    x: mediaScreenGeo.size.width * 0.5,
                    y: mediaScreenGeo.size.height * 0.5
                )
            }
            .ignoresSafeArea()
            
            
            // ----------------------------------------------------
            // 4. UIコントロール層（GeometryReaderを使わず独立した@ObservedObjectサブビューで確実に再描画）
            // ----------------------------------------------------
            
            VStack(spacing: 0) {
                TopOverlayBar(
                    vm: vm,
                    entitlement: entitlement,
                    isPortrait: isPortraitScreen,
                    safeAreaTop: screenLayout.safeAreaTop,
                    showRecoveredVideosSheet: $showRecoveredVideosSheet,
                    showPaywallSheet: $showPaywallSheet,
                    showSettingsSheet: $showSettingsSheet
                )
                Spacer(minLength: 0)
            }

            if vm.isCameraPermissionDenied && !vm.isVideoMode {
                VStack(spacing: 14) {
                    Image(systemName: "video.slash.fill")
                        .font(.system(size: 36))
                        .foregroundStyle(.orange)
                    Text("カメラへのアクセスが許可されていません")
                        .font(.headline)
                        .foregroundStyle(.white)
                    Text("リアルタイムの弾道計測と録画を行うには、設定アプリからカメラへのアクセスを許可してください。左下の「IMPORT」から撮影済み動画を解析することも可能です。")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.85))
                        .multilineTextAlignment(.center)
                    Button {
                        vm.openSystemSettings()
                    } label: {
                        Label("設定アプリを開く", systemImage: "gear")
                            .font(.subheadline.bold())
                            .padding(.horizontal, 18)
                            .padding(.vertical, 10)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.blue)
                }
                .padding(24)
                .frame(maxWidth: 360)
                .background(Color.black.opacity(0.86))
                .clipShape(RoundedRectangle(cornerRadius: 20))
                .padding(.horizontal, 24)
            }
            
            VStack {
                Spacer()
                HStack {
                    PhotosPicker(selection: $selectedItem, matching: .videos) {
                        VStack(spacing: 4) {
                            Image(systemName: "video.badge.plus")
                                .font(.title3)
                            Text("IMPORT")
                                .font(.system(size: 8, weight: .black))
                        }
                        .padding(10)
                        .background(Color.black.opacity(0.6))
                        .foregroundColor(.white)
                        .clipShape(Circle())
                        .shadow(radius: 4)
                    }
                    Spacer()
                }
                .padding(.leading, 24)
                .padding(.bottom, 55) // ★ 少し下げて押しやすく調整
            }
            .ignoresSafeArea()
            .onChange(of: selectedItem) {
                guard let item = selectedItem else { return }
                vm.beginVideoImportLoading()
                Task {
                    do {
                        guard let video = try await item.loadTransferable(
                            type: ImportedVideoFile.self
                        ) else {
                            await MainActor.run {
                                selectedItem = nil
                                vm.handleVideoImportFailure(
                                    "選択した動画を読み込めませんでした。"
                                )
                            }
                            return
                        }

                        await MainActor.run {
                            selectedItem = nil
                            vm.prepareVideoAnalysis(at: video.url)
                        }
                    } catch {
                        await MainActor.run {
                            selectedItem = nil
                            vm.handleVideoImportFailure(
                                "動画の読み込みに失敗しました。別の動画を選択してください。"
                            )
                        }
                    }
                }
            }
            
            VStack {
                Spacer()
                BottomControlBar(vm: vm)
            }
            .ignoresSafeArea()
        }
        .onGeometryChange(for: ScreenLayoutMetrics.self) { proxy in
            ScreenLayoutMetrics(
                size: proxy.size,
                safeAreaTop: proxy.safeAreaInsets.top
            )
        } action: { newMetrics in
            screenLayout = newMetrics
        }
        .onAppear {
            isScreenVisible = true
            vm.canBeginMeasurementGate = {
                if entitlement.canStartMeasurement {
                    return true
                } else {
                    showPaywallSheet = true
                    return false
                }
            }
            vm.onShotCompleted = {
                _ = entitlement.recordCompletedMeasurement()
            }
            vm.syncCaptureQuality(isProUnlocked: entitlement.canUse4KCapture)
            vm.refreshRecoveredVideos()
            vm.refreshPermissionStatuses()
            if !vm.isVideoMode {
                vm.camera.start()
            }
            if !hasAcceptedEstimationDisclaimer {
                showDisclaimerSheet = true
            }
        }
        .onDisappear {
            isScreenVisible = false
            vm.stopMeasurement()
        }
        .statusBar(hidden: true)
        .persistentSystemOverlays(.hidden)
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active {
                entitlement.refreshDailyQuotaIfNeeded()
            }
            vm.handleScenePhaseChange(newPhase, isScreenVisible: isScreenVisible)
        }
        .onChange(of: entitlement.isProUnlocked) { _, unlocked in
            vm.syncCaptureQuality(isProUnlocked: unlocked)
        }
        .sheet(isPresented: $showRecoveredVideosSheet) {
            RecoveredVideosSheet(vm: vm)
        }
        .sheet(isPresented: $showPaywallSheet) {
            ProPaywallSheet(entitlement: entitlement)
        }
        .sheet(isPresented: $showSettingsSheet) {
            SettingsSheet(vm: vm, entitlement: entitlement)
        }
        .sheet(isPresented: $showDisclaimerSheet) {
            EstimationDisclaimerSheet {
                hasAcceptedEstimationDisclaimer = true
                showDisclaimerSheet = false
            }
        }
    }
    
    private struct LayoutData {
        let startX: CGFloat
        let startY: CGFloat
        let apexX: CGFloat
        let apexY: CGFloat
        let carryX: CGFloat
        let carryY: CGFloat
        let isTooClose: Bool
    }
    
    private func calculateLayout(points: [CGPoint], width: CGFloat, height: CGFloat) -> LayoutData {
        guard let firstPt = points.first, let lastPt = points.last else {
            return LayoutData(startX: 0, startY: 0, apexX: 0, apexY: 0, carryX: 0, carryY: 0, isTooClose: false)
        }
        
        var apexIdx = 0
        var minY = firstPt.y
        for (i, p) in points.enumerated() {
            if p.y < minY {
                minY = p.y
                apexIdx = i
            }
        }
        
        let apexPt = points[apexIdx]
        let startX = firstPt.x * width
        let startY = firstPt.y * height
        let apexX = apexPt.x * width
        let apexY = apexPt.y * height
        let carryX = lastPt.x * width
        let carryY = lastPt.y * height
        let isTooClose = hypot(apexX - carryX, apexY - carryY) < (width * 0.15)
        
        return LayoutData(
            startX: startX,
            startY: startY,
            apexX: apexX,
            apexY: apexY,
            carryX: carryX,
            carryY: carryY,
            isTooClose: isTooClose
        )
    }
    
    private func normalizedPointForAspectFillTap(
        location: CGPoint,
        containerSize: CGSize,
        imageSize: CGSize
    ) -> CGPoint {
        guard containerSize.width > 0,
              containerSize.height > 0,
              imageSize.width > 0,
              imageSize.height > 0 else {
            return CGPoint(x: 0.5, y: 0.5)
        }

        let scale = max(
            containerSize.width / imageSize.width,
            containerSize.height / imageSize.height
        )

        let displayedWidth = imageSize.width * scale
        let displayedHeight = imageSize.height * scale

        let cropX = max(
            0,
            (displayedWidth - containerSize.width) / 2.0
        )

        let cropY = max(
            0,
            (displayedHeight - containerSize.height) / 2.0
        )

        let imageX = (location.x + cropX) / scale
        let imageY = (location.y + cropY) / scale

        let normalizedX = min(
            max(imageX / imageSize.width, 0.0),
            1.0
        )

        let normalizedY = min(
            max(imageY / imageSize.height, 0.0),
            1.0
        )

        return CGPoint(
            x: normalizedX,
            y: normalizedY
        )
    }
    
    nonisolated static func mediaContainerSize(
        screenSize: CGSize,
        thumbnailSize: CGSize?
    ) -> CGSize {
        guard screenSize.width > 0, screenSize.height > 0 else {
            return .zero
        }
        let isPortraitScreen = screenSize.height > screenSize.width

        if isPortraitScreen {
            if let thumb = thumbnailSize,
               thumb.width > 0,
               thumb.height > 0,
               thumb.width > thumb.height {
                let fittedHeight = min(
                    screenSize.height,
                    screenSize.width * (thumb.height / thumb.width)
                )
                return CGSize(width: screenSize.width, height: fittedHeight)
            }
            return screenSize
        } else {
            if let thumb = thumbnailSize,
               thumb.width > 0,
               thumb.height > 0,
               thumb.height > thumb.width {
                let fittedWidth = min(
                    screenSize.width,
                    screenSize.height * (thumb.width / thumb.height)
                )
                return CGSize(width: fittedWidth, height: screenSize.height)
            }
            let targetAspect: CGFloat = 16.0 / 9.0
            let screenAspect = screenSize.width / screenSize.height
            if screenAspect >= targetAspect {
                return CGSize(
                    width: screenSize.height * targetAspect,
                    height: screenSize.height
                )
            } else {
                return CGSize(
                    width: screenSize.width,
                    height: screenSize.width / targetAspect
                )
            }
        }
    }

    private func displayPointForAspectFillNormalizedPoint(
        normalizedPoint: CGPoint,
        containerSize: CGSize,
        imageSize: CGSize
    ) -> CGPoint {
        guard containerSize.width > 0,
              containerSize.height > 0,
              imageSize.width > 0,
              imageSize.height > 0 else {
            return CGPoint(
                x: containerSize.width / 2,
                y: containerSize.height / 2
            )
        }

        let scale = max(
            containerSize.width / imageSize.width,
            containerSize.height / imageSize.height
        )

        let displayedWidth = imageSize.width * scale
        let displayedHeight = imageSize.height * scale

        let cropX = max(
            0,
            (displayedWidth - containerSize.width) / 2
        )

        let cropY = max(
            0,
            (displayedHeight - containerSize.height) / 2
        )

        return CGPoint(
            x: normalizedPoint.x * displayedWidth - cropX,
            y: normalizedPoint.y * displayedHeight - cropY
        )
    }

    private func displayNormalizedPoints(
        _ points: [CGPoint],
        containerSize: CGSize,
        thumbnailSize: CGSize?
    ) -> [CGPoint] {
        guard let thumbnailSize,
              containerSize.width > 0,
              containerSize.height > 0,
              thumbnailSize.width > 0,
              thumbnailSize.height > 0 else {
            return points
        }

        return points.map { point in
            let displayPoint = displayPointForAspectFillNormalizedPoint(
                normalizedPoint: point,
                containerSize: containerSize,
                imageSize: thumbnailSize
            )
            return CGPoint(
                x: displayPoint.x / containerSize.width,
                y: displayPoint.y / containerSize.height
            )
        }
    }
}

struct TopOverlayBar: View {
    @ObservedObject var vm: MeasurementViewModel
    @ObservedObject var entitlement: EntitlementManager
    let isPortrait: Bool
    let safeAreaTop: CGFloat
    @Binding var showRecoveredVideosSheet: Bool
    @Binding var showPaywallSheet: Bool
    @Binding var showSettingsSheet: Bool

    private var topPadding: CGFloat {
        if isPortrait {
            return safeAreaTop >= 20 ? 8 : max(16, 54 - safeAreaTop)
        } else {
            return max(12, 16 - safeAreaTop)
        }
    }

    var body: some View {
        VStack(spacing: 10) {
            if isPortrait {
                VStack(spacing: 8) {
                    HStack(spacing: 8) {
                        clubMenuButton
                        Spacer(minLength: 8)
                        statsToggleButton
                        zoomControlPill
                        settingsButton
                    }
                    HStack(spacing: 8) {
                        proQuotaButton
                        if !vm.recoveredVideos.isEmpty {
                            recoveredVideosButton
                        }
                        Spacer()
                    }
                }
                .padding(.horizontal, 16)
            } else {
                HStack(spacing: 8) {
                    clubMenuButton
                    Spacer(minLength: 8)
                    if !vm.recoveredVideos.isEmpty {
                        recoveredVideosButton
                    }
                    proQuotaButton
                    statsToggleButton
                    zoomControlPill
                    settingsButton
                }
                .padding(.horizontal, 16)
            }

            if let hint = vm.renderedHintBanner {
                HStack {
                    Spacer()
                    Text(hint)
                        .font(.subheadline)
                        .bold()
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .background(Color.black.opacity(0.5))
                        .foregroundStyle(Color.white)
                        .clipShape(Capsule())
                        .id(hint)
                    Spacer()
                }
                .padding(.horizontal, 16)
            }

            if vm.isRecording && vm.videoThumbnail == nil {
                HStack(spacing: 6) {
                    Circle()
                        .fill(Color.red)
                        .frame(width: 12, height: 12)
                    Text("REC")
                        .font(.headline)
                        .bold()
                        .foregroundStyle(.white)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Color.black.opacity(0.6))
                .clipShape(Capsule())
            }

            if let thermalMessage = vm.thermalWarningMessage {
                HStack(spacing: 6) {
                    Image(systemName: "thermometer.sun.fill")
                        .font(.caption)
                    Text(thermalMessage)
                        .font(.caption2.bold())
                        .lineLimit(2)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.orange.opacity(0.88))
                .foregroundStyle(.white)
                .clipShape(Capsule())
                .padding(.horizontal, 16)
            }

            if let prompt = vm.activePermissionPrompt,
               !(prompt.kind == .camera && !vm.isVideoMode) {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.yellow)
                    Text(prompt.message)
                        .font(.caption)
                        .foregroundStyle(.white)
                        .lineLimit(3)
                    Button("設定を開く") {
                        vm.openSystemSettings()
                    }
                    .font(.caption.bold())
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.blue)
                    .foregroundStyle(.white)
                    .clipShape(Capsule())

                    Button {
                        vm.dismissPermissionPrompt()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.white.opacity(0.8))
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color.black.opacity(0.82))
                .clipShape(RoundedRectangle(cornerRadius: 14))
                .padding(.horizontal, 16)
            }
        }
        .padding(.top, topPadding)
    }

    private var clubMenuButton: some View {
        Menu {
            Button(MeasurementViewModel.autoClubOption) {
                vm.selectedClub = MeasurementViewModel.autoClubOption
            }
            Divider()
            ForEach(MeasurementViewModel.supportedClubs, id: \.self) { club in
                Button(club) {
                    vm.selectedClub = club
                }
            }
        } label: {
            Text(vm.selectedClub)
                .bold()
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color.black.opacity(0.6))
                .foregroundStyle(.white)
                .clipShape(Capsule())
        }
    }

    private var recoveredVideosButton: some View {
        Button {
            vm.refreshRecoveredVideos()
            showRecoveredVideosSheet = true
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.arrow.trianglehead.2.clockwise.rotate.90")
                    .font(.caption)
                Text("未保存 \(vm.recoveredVideos.count)")
                    .font(.caption)
                    .bold()
                    .lineLimit(1)
            }
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color.orange.opacity(0.88))
            .foregroundStyle(.white)
            .clipShape(Capsule())
        }
    }

    private var proQuotaButton: some View {
        Button {
            showPaywallSheet = true
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "crown.fill")
                    .font(.caption2)
                    .foregroundStyle(.yellow)
                Text(
                    entitlement.isProUnlocked
                    ? "PRO"
                    : "残り\(entitlement.remainingFreeShotsToday)回"
                )
                .font(.caption)
                .bold()
                .lineLimit(1)
            }
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color.black.opacity(0.6))
            .foregroundStyle(.white)
            .clipShape(Capsule())
        }
    }

    private var statsToggleButton: some View {
        Button {
            vm.showMetricsOverlay.toggle()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: vm.showMetricsOverlay ? "tag.fill" : "tag.slash.fill")
                    .font(.caption)
                Text(vm.showMetricsOverlay ? "STATS ON" : "STATS OFF")
                    .font(.caption)
                    .bold()
                    .lineLimit(1)
            }
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(vm.showMetricsOverlay ? Color.blue.opacity(0.85) : Color.black.opacity(0.6))
            .foregroundStyle(.white)
            .clipShape(Capsule())
        }
    }

    private var zoomControlPill: some View {
        HStack(spacing: 4) {
            zoomButton("1x", scale: 1.0)
            zoomButton("2x", scale: 2.0)
        }
        .fixedSize(horizontal: true, vertical: false)
        .padding(4)
        .background(Color.black.opacity(0.6))
        .clipShape(Capsule())
    }

    private var settingsButton: some View {
        Button {
            showSettingsSheet = true
        } label: {
            Image(systemName: "gearshape.fill")
                .font(.subheadline)
                .padding(9)
                .background(Color.black.opacity(0.6))
                .foregroundStyle(.white)
                .clipShape(Circle())
        }
    }

    @ViewBuilder
    private func zoomButton(_ title: String, scale: CGFloat) -> some View {
        Button(action: { vm.setZoom(scale: scale) }) {
            Text(title)
                .font(.caption)
                .bold()
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(vm.currentZoomScale == scale ? Color.blue : Color.clear)
                .foregroundStyle(Color.white)
                .clipShape(Capsule())
        }
    }
}

// ★ 追加：キュッとフォーカスされるアニメーションを持つロックオン枠
struct FocusCircleView: View {
    let position: CGPoint
    let size: CGFloat
    
    @State private var scale: CGFloat = 1.8
    @State private var opacity: Double = 0.0
    
    var body: some View {
        Circle()
            // 視認性の良い明るめの青にし、少しだけ太くする
            .stroke(Color(red: 0.05, green: 0.4, blue: 0.9), lineWidth: 2.5)
            // ほんのり光るグロー効果を追加してハイテク感を演出
            .shadow(color: Color.blue.opacity(0.5), radius: 4, x: 0, y: 0)
            .frame(width: size, height: size)
            .position(x: position.x, y: position.y)
            .scaleEffect(scale)
            .opacity(opacity)
            .onAppear {
                // スプリングアニメーションでキュッと吸い付く動き
                withAnimation(.spring(response: 0.3, dampingFraction: 0.5, blendDuration: 0)) {
                    scale = 1.0
                    opacity = 1.0
                }
            }
    }
}

struct PopupBubbleView: View {
    let text: String
    let gradientColors: [Color]
    let arrowDirection: ArrowDirection
    
    enum ArrowDirection { case left, right, bottom, bottomRight }
    
    var body: some View {
        HStack(spacing: 0) {
            if arrowDirection == .left {
                TriangleShape()
                    .fill(gradientColors.first!)
                    .frame(width: 10, height: 7)
                    .rotationEffect(.degrees(-90))
                    .offset(x: 4)
            }
            
            Text(text)
                .font(.system(size: 12, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(LinearGradient(colors: gradientColors, startPoint: .topLeading, endPoint: .bottomTrailing))
                .cornerRadius(6)
                .shadow(color: .black.opacity(0.3), radius: 4, x: 0, y: 2)
                
            if arrowDirection == .right {
                TriangleShape()
                    .fill(gradientColors.first!)
                    .frame(width: 10, height: 7)
                    .rotationEffect(.degrees(90))
                    .offset(x: -4)
            }
        }
        .fixedSize()
        .overlay(alignment: .bottom) {
            if arrowDirection == .bottom {
                TriangleShape()
                    .fill(gradientColors.first!)
                    .frame(width: 10, height: 7)
                    .rotationEffect(.degrees(180))
                    .offset(y: 8)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if arrowDirection == .bottomRight {
                TriangleShape()
                    .fill(gradientColors.first!)
                    .frame(width: 10, height: 7)
                    .rotationEffect(.degrees(135))
                    .offset(x: 5, y: 5)
            }
        }
    }
}

struct TriangleShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.midX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

struct TargetGuideOverlay: View {
    var body: some View {
        GeometryReader { geo in
            let w = max(geo.size.width * 0.12, 64)
            ZStack {
                RoundedRectangle(cornerRadius: 12)
                    .stroke(Color.yellow.opacity(0.9), style: StrokeStyle(lineWidth: 3, dash: [8]))
                    .frame(width: w, height: w)
                
                Circle()
                    .fill(Color.yellow.opacity(0.8))
                    .frame(width: 4, height: 4)

                Text("PLACE BALL")
                    .font(.caption2)
                    .bold()
                    .foregroundStyle(.yellow)
                    .offset(y: w/2 + 18)
            }
            // ★ 修正: Auto Modeの枠を少し上(0.72 -> 0.65)にずらし、マット端の誤検知を防ぎます
            .position(x: geo.size.width * 0.5, y: geo.size.height * 0.65)
        }
    }
}

struct DebugBoundingBoxOverlay: View {
    let boxNormalized: CGRect?
    
    var body: some View {
        if let rect = boxNormalized {
            GeometryReader { geo in
                Circle()
                    .stroke(Color(red: 0.05, green: 0.1, blue: 0.55), lineWidth: 2.0)
                    .frame(width: rect.size.width * geo.size.width, height: rect.size.height * geo.size.height)
                    .position(x: rect.midX * geo.size.width, y: rect.midY * geo.size.height)
            }
        }
    }
}

struct BottomControlBar: View {
    @ObservedObject var vm: MeasurementViewModel

    var body: some View {
        HStack {
            HStack(spacing: 6) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 8, height: 8)

                Text(vm.phase.rawValue)
                    .bold()
                    .font(.system(size: 10))
                    .foregroundStyle(.white)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Color.black.opacity(0.6))
            .clipShape(Capsule())
            .allowsHitTesting(false)

            Spacer()

            if vm.isVideoMode {
                Button(action: {
                    vm.returnToLiveCamera()
                }) {
                    Label("Camera", systemImage: "camera.fill")
                        .font(.footnote)
                        .bold()
                }
                .buttonStyle(.borderedProminent)
                .tint(.blue)
            }

            Button(action: {
                vm.startAutoMode()
            }) {
                Label("Auto Mode", systemImage: "bolt.fill")
                    .font(.footnote)
                    .bold()
            }
            .buttonStyle(.borderedProminent)
            .tint(.orange)

            Button {
                vm.resetTracer()
            } label: {
                Text("Reset")
                    .font(.footnote)
                    .bold()
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(Color.black.opacity(0.6))
                    .clipShape(Capsule())
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var statusColor: Color {
        switch vm.phase {
        case .idle:
            return .gray

        case .searching:
            return .blue

        case .armed:
            return .green

        case .shotTracking:
            return .red

        case .waitingForNextBall:
            return .orange
        }
    }
}

struct RecoveredVideosSheet: View {
    @ObservedObject var vm: MeasurementViewModel
    @Environment(\.dismiss) private var dismiss

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .medium
        return formatter
    }()

    var body: some View {
        NavigationStack {
            Group {
                if vm.recoveredVideos.isEmpty {
                    ContentUnavailableView(
                        "未保存の動画はありません",
                        systemImage: "checkmark.circle",
                        description: Text("すべての退避動画が保存されました。")
                    )
                } else {
                    List {
                        if vm.isPhotoAddPermissionDenied {
                            Section {
                                VStack(alignment: .leading, spacing: 8) {
                                    Text("写真ライブラリへの保存権限がオフになっています。「設定を開く」から許可するか、「取り出し」ボタンでファイルアプリ等へ保存できます。")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    Button("設定アプリを開く") {
                                        vm.openSystemSettings()
                                    }
                                    .font(.caption.bold())
                                }
                                .padding(.vertical, 4)
                            }
                        }

                        Section {
                            ForEach(vm.recoveredVideos) { item in
                                HStack(spacing: 10) {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(item.fileName)
                                            .font(.subheadline)
                                            .bold()
                                            .lineLimit(1)
                                        Text(
                                            "\(Self.dateFormatter.string(from: item.createdAt))  •  \(ByteCountFormatter.string(fromByteCount: item.fileSizeBytes, countStyle: .file))"
                                        )
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    }

                                    Spacer()

                                    ShareLink(item: item.url) {
                                        Label("取り出し", systemImage: "square.and.arrow.up")
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)

                                    if vm.resavingVideoPaths.contains(item.id) {
                                        ProgressView()
                                    } else {
                                        Button("再保存") {
                                            vm.resaveRecoveredVideo(item)
                                        }
                                        .buttonStyle(.borderedProminent)
                                        .controlSize(.small)
                                    }
                                }
                                .padding(.vertical, 4)
                            }
                        }
                    }
                }
            }
            .navigationTitle("未保存の動画")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("閉じる") {
                        dismiss()
                    }
                }
            }
            .onAppear {
                vm.refreshRecoveredVideos()
            }
        }
    }
}

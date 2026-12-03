import SwiftUI
import AVFoundation
import Photos

struct ProPaywallSheet: View {
    @ObservedObject var entitlement: EntitlementManager
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    VStack(spacing: 10) {
                        Image(systemName: "crown.fill")
                            .font(.system(size: 44))
                            .foregroundStyle(
                                LinearGradient(
                                    colors: [.yellow, .orange],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )

                        Text(entitlement.proProduct?.displayName ?? "MajorMeasure Pro")
                            .font(.title2.bold())

                        Text(
                            entitlement.proProduct?.description ??
                            "1日の計測回数制限を解除し、無制限のショット計測・動画保存と4K/60fps高精細撮影モードを解放します（買い切り）。"
                        )
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    }
                    .padding(.top, 8)

                    VStack(alignment: .leading, spacing: 14) {
                        featureRow(
                            icon: "infinity",
                            title: "1日の計測＆動画書き出しが無制限",
                            subtitle: "無料プラン（1日\(entitlement.freeDailyLimit)回まで）の制限を完全解除"
                        )
                        featureRow(
                            icon: "4k.tv.fill",
                            title: "4K / 60fps 高精細カメラ撮影モード",
                            subtitle: "設定画面から1080p標準モードと4K高精細モードを切替可能"
                        )
                        featureRow(
                            icon: "checkmark.seal.fill",
                            title: "買い切り（非消耗型・追加課金なし）",
                            subtitle: "一度の購入で永続利用・機種変更時も無料で復元可能"
                        )
                    }
                    .padding(16)
                    .background(Color(.secondarySystemBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 16))

                    if let message = entitlement.statusMessage {
                        Text(message)
                            .font(.footnote)
                            .foregroundStyle(entitlement.isProUnlocked ? .green : .orange)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 8)
                    }

                    if entitlement.isProUnlocked {
                        Label("MajorMeasure Pro 解除済み", systemImage: "checkmark.circle.fill")
                            .font(.headline)
                            .foregroundStyle(.green)
                            .padding(.vertical, 12)
                    } else {
                        VStack(spacing: 12) {
                            if let product = entitlement.proProduct {
                                Button {
                                    Task {
                                        let ok = await entitlement.purchasePro()
                                        if ok {
                                            dismiss()
                                        }
                                    }
                                } label: {
                                    HStack {
                                        if entitlement.isPurchasing {
                                            ProgressView()
                                                .tint(.white)
                                        } else {
                                            Text("\(product.displayPrice) で Pro を購入（買い切り）")
                                                .font(.headline)
                                        }
                                    }
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 14)
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(.orange)
                                .disabled(entitlement.isPurchasing)
                            } else if entitlement.isLoadingProducts {
                                HStack(spacing: 8) {
                                    ProgressView()
                                    Text("価格情報を読み込み中...")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.vertical, 10)
                            } else {
                                VStack(spacing: 8) {
                                    Text("App Storeから商品情報を取得できませんでした。通信環境をご確認の上、再読み込みしてください。")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .multilineTextAlignment(.center)
                                    Button("価格情報を再読み込み") {
                                        Task {
                                            await entitlement.refreshProducts()
                                        }
                                    }
                                    .buttonStyle(.bordered)
                                }
                            }

                            Button {
                                Task {
                                    let restored = await entitlement.restorePurchases()
                                    if restored {
                                        dismiss()
                                    }
                                }
                            } label: {
                                Text("購入を復元（Restore Purchases）")
                                    .font(.subheadline.weight(.semibold))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 8)
                            }
                            .buttonStyle(.bordered)
                            .disabled(entitlement.isPurchasing)
                        }
                    }

                    Divider()

                    VStack(spacing: 8) {
                        Text("※ 表示される速度・打ち出し角・最高到達点・飛距離はカメラ映像と番手モデルに基づく推定値であり、実測値ではありません。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)

                        HStack(spacing: 20) {
                            Link("利用規約", destination: AppLegalLinks.termsOfUseURL)
                            Link("プライバシーポリシー", destination: AppLegalLinks.privacyPolicyURL)
                        }
                        .font(.caption.weight(.medium))
                    }
                    .padding(.bottom, 12)
                }
                .padding(.horizontal, 20)
            }
            .navigationTitle("MajorMeasure Pro")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("閉じる") {
                        dismiss()
                    }
                }
            }
            .task {
                entitlement.clearStatusMessage()
                if entitlement.proProduct == nil {
                    await entitlement.refreshEntitlementsAndProducts()
                } else {
                    await entitlement.refreshCurrentEntitlements()
                }
            }
        }
    }

    @ViewBuilder
    private func featureRow(icon: String, title: String, subtitle: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(.orange)
                .frame(width: 28)

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.subheadline.bold())
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

struct SettingsSheet: View {
    @ObservedObject var vm: MeasurementViewModel
    @ObservedObject var entitlement: EntitlementManager
    @Environment(\.dismiss) private var dismiss
    @State private var showPaywall = false

    var body: some View {
        NavigationStack {
            List {
                Section("プラン・利用状況") {
                    if entitlement.isProUnlocked {
                        HStack {
                            Label("MajorMeasure Pro", systemImage: "crown.fill")
                                .foregroundStyle(.orange)
                                .font(.headline)
                            Spacer()
                            Text("無制限")
                                .font(.subheadline.bold())
                                .foregroundStyle(.green)
                        }
                    } else {
                        HStack {
                            Text("本日の無料計測残り")
                            Spacer()
                            Text("\(entitlement.remainingFreeShotsToday) / \(entitlement.freeDailyLimit) 回")
                                .font(.subheadline.bold())
                        }

                        Button {
                            showPaywall = true
                        } label: {
                            Label("MajorMeasure Pro を解除（無制限・4K対応）", systemImage: "crown.fill")
                                .foregroundStyle(.orange)
                        }

                        Button("購入を復元（Restore Purchases）") {
                            Task {
                                await entitlement.restorePurchases()
                            }
                        }
                    }

                    if let statusMessage = entitlement.statusMessage {
                        Text(statusMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                #if DEBUG
                Section {
                    Toggle(
                        isOn: Binding(
                            get: { entitlement.isDebugProOverrideEnabled },
                            set: { enabled in
                                entitlement.debugSetProOverride(enabled)
                                vm.syncCaptureQuality(isProUnlocked: entitlement.canUse4KCapture)
                            }
                        )
                    ) {
                        Label("デバッグ用PRO切替", systemImage: "ladybug.fill")
                    }

                    HStack {
                        Text("無料枠カウント（当日）")
                        Spacer()
                        Text("残り \(entitlement.debugRemainingFreeQuotaCount) / \(entitlement.freeDailyLimit) 回")
                            .font(.subheadline.bold())
                            .foregroundStyle(.secondary)
                    }

                    Button {
                        entitlement.debugResetDailyFreeShots()
                    } label: {
                        Label("無料回数をリセット", systemImage: "arrow.counterclockwise")
                    }
                } header: {
                    Text("開発・テスト用（DEBUG限定）")
                } footer: {
                    Text("#if DEBUG により開発ビルドでのみ表示されます。App Store公開版（Release / Archiveビルド）には一切表示・同梱されません。")
                }
                #endif

                Section {
                    ForEach(CameraManager.CaptureQualityPreset.allCases, id: \.rawValue) { preset in
                        Button {
                            if preset == .uhd4k60 && !entitlement.canUse4KCapture {
                                showPaywall = true
                            } else {
                                _ = vm.setCaptureQualityPreset(
                                    preset,
                                    isProUnlocked: entitlement.canUse4KCapture
                                )
                            }
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(preset.displayTitle)
                                        .foregroundStyle(.primary)
                                    if preset == .uhd4k60 && !entitlement.canUse4KCapture {
                                        Text("MajorMeasure Pro で選択可能")
                                            .font(.caption2)
                                            .foregroundStyle(.orange)
                                    }
                                }
                                Spacer()
                                if vm.captureQualityPreset == preset {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(.blue)
                                        .bold()
                                } else if preset == .uhd4k60 && !entitlement.canUse4KCapture {
                                    Image(systemName: "lock.fill")
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }

                    HStack {
                        Text("本体温度ステータス")
                        Spacer()
                        Text(vm.thermalWarningMessage != nil ? "発熱抑制中" : "正常")
                            .foregroundStyle(vm.thermalWarningMessage != nil ? .orange : .green)
                            .font(.subheadline.bold())
                    }
                } header: {
                    Text("カメラ画質・発熱対策")
                } footer: {
                    Text("長時間の撮影による発熱やバッテリー消費を抑えるため、標準は1080p / 60fpsに設定されています。本体が高温になった場合は自動でフレームレートと検出頻度を下げて保護します。")
                }

                Section("アクセス権限") {
                    permissionRow(
                        title: "カメラ",
                        statusText: cameraStatusLabel,
                        isWarning: vm.isCameraPermissionDenied
                    )
                    permissionRow(
                        title: "マイク（打球音検知・任意）",
                        statusText: microphoneStatusLabel,
                        isWarning: false
                    )
                    permissionRow(
                        title: "写真ライブラリ（保存）",
                        statusText: photoStatusLabel,
                        isWarning: vm.isPhotoAddPermissionDenied
                    )

                    Button {
                        vm.openSystemSettings()
                    } label: {
                        Label("設定アプリを開く", systemImage: "gear")
                    }
                }

                Section(AppLegalLinks.estimationDisclaimerTitle) {
                    Text(AppLegalLinks.estimationDisclaimerBody)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section("規約・プライバシー") {
                    Link(destination: AppLegalLinks.termsOfUseURL) {
                        Label("利用規約（EULA）", systemImage: "doc.text")
                    }
                    Link(destination: AppLegalLinks.privacyPolicyURL) {
                        Label("プライバシーポリシー", systemImage: "hand.raised")
                    }
                }
            }
            .navigationTitle("設定・情報")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("閉じる") {
                        dismiss()
                    }
                }
            }
            .onAppear {
                vm.refreshPermissionStatuses()
                entitlement.refreshDailyQuotaIfNeeded()
            }
            .sheet(isPresented: $showPaywall) {
                ProPaywallSheet(entitlement: entitlement)
            }
        }
    }

    private var cameraStatusLabel: String {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: return "許可済み"
        case .notDetermined: return "未確認"
        case .denied, .restricted: return "未許可（要設定変更）"
        @unknown default: return "不明"
        }
    }

    private var microphoneStatusLabel: String {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return "許可済み"
        case .notDetermined: return "未確認"
        case .denied, .restricted: return "未許可（映像のみで計測可能）"
        @unknown default: return "不明"
        }
    }

    private var photoStatusLabel: String {
        switch PHPhotoLibrary.authorizationStatus(for: .addOnly) {
        case .authorized, .limited: return "許可済み"
        case .notDetermined: return "未確認"
        case .denied, .restricted: return "未許可（アプリ内退避・共有可能）"
        @unknown default: return "不明"
        }
    }

    @ViewBuilder
    private func permissionRow(title: String, statusText: String, isWarning: Bool) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(statusText)
                .font(.caption.bold())
                .foregroundStyle(isWarning ? .red : .secondary)
        }
    }
}

struct EstimationDisclaimerSheet: View {
    let onAccept: () -> Void

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                Spacer(minLength: 12)

                Image(systemName: "info.circle.fill")
                    .font(.system(size: 48))
                    .foregroundStyle(.blue)

                Text(AppLegalLinks.estimationDisclaimerTitle)
                    .font(.title3.bold())
                    .multilineTextAlignment(.center)

                Text(AppLegalLinks.estimationDisclaimerBody)
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)
                    .padding(18)
                    .background(Color(.secondarySystemBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 16))

                Spacer()

                Button {
                    onAccept()
                } label: {
                    Text("確認して始める")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                }
                .buttonStyle(.borderedProminent)
                .tint(.blue)
            }
            .padding(24)
            .interactiveDismissDisabled(true)
        }
    }
}

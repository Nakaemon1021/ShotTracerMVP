import Foundation
import Combine
import StoreKit

struct StoreProductSummary: Identifiable, Equatable, Sendable {
    let id: String
    let displayName: String
    let description: String
    let displayPrice: String
}

enum StorePurchaseOutcome: Equatable, Sendable {
    case purchased
    case userCancelled
    case pending
    case failedVerification(String)
}

struct VerifiedEntitlementState: Equatable, Sendable {
    let hasActiveProEntitlement: Bool
    let hasUnverifiedEntitlement: Bool
}

protocol StoreKitClientProtocol: Sendable {
    func fetchProducts(ids: [String]) async throws -> [StoreProductSummary]
    func purchase(productID: String) async throws -> StorePurchaseOutcome
    func currentProEntitlement(productID: String) async -> VerifiedEntitlementState
    func syncAndRestore(productID: String) async throws -> VerifiedEntitlementState
    func observeTransactionUpdates(
        productID: String,
        onEntitlementChanged: @escaping @Sendable (VerifiedEntitlementState) async -> Void
    ) -> Task<Void, Never>
}

enum StoreVerificationError: LocalizedError {
    case failedVerification
    case productNotFound

    var errorDescription: String? {
        switch self {
        case .failedVerification:
            return "購入情報の署名検証に失敗しました。"
        case .productNotFound:
            return "App Storeから商品情報を取得できませんでした。"
        }
    }
}

final class LiveStoreKitClient: StoreKitClientProtocol {
    nonisolated init() {}

    nonisolated private static func checkVerified<T>(_ result: VerificationResult<T>) throws -> T {
        switch result {
        case .unverified:
            throw StoreVerificationError.failedVerification
        case .verified(let safe):
            return safe
        }
    }

    nonisolated func fetchProducts(ids: [String]) async throws -> [StoreProductSummary] {
        let products = try await Product.products(for: ids)
        return products.map {
            StoreProductSummary(
                id: $0.id,
                displayName: $0.displayName,
                description: $0.description,
                displayPrice: $0.displayPrice
            )
        }
    }

    nonisolated func purchase(productID: String) async throws -> StorePurchaseOutcome {
        let products = try await Product.products(for: [productID])
        guard let product = products.first else {
            throw StoreVerificationError.productNotFound
        }

        let result = try await product.purchase()
        switch result {
        case .success(let verification):
            do {
                let transaction = try Self.checkVerified(verification)
                let isRevoked = (transaction.revocationDate != nil)
                await transaction.finish()
                return isRevoked
                    ? .failedVerification("この購入は取り消されています。")
                    : .purchased
            } catch {
                return .failedVerification(error.localizedDescription)
            }
        case .userCancelled:
            return .userCancelled
        case .pending:
            return .pending
        @unknown default:
            return .userCancelled
        }
    }

    nonisolated func currentProEntitlement(productID: String) async -> VerifiedEntitlementState {
        var hasVerifiedPro = false
        var sawUnverified = false

        for await entitlementResult in Transaction.currentEntitlements {
            switch entitlementResult {
            case .verified(let transaction):
                guard transaction.productID == productID else { continue }
                if transaction.revocationDate == nil && !transaction.isUpgraded {
                    hasVerifiedPro = true
                }
            case .unverified(let transaction, _):
                if transaction.productID == productID {
                    sawUnverified = true
                }
            }
        }

        return VerifiedEntitlementState(
            hasActiveProEntitlement: hasVerifiedPro,
            hasUnverifiedEntitlement: sawUnverified
        )
    }

    nonisolated func syncAndRestore(productID: String) async throws -> VerifiedEntitlementState {
        try await AppStore.sync()
        return await currentProEntitlement(productID: productID)
    }

    nonisolated func observeTransactionUpdates(
        productID: String,
        onEntitlementChanged: @escaping @Sendable (VerifiedEntitlementState) async -> Void
    ) -> Task<Void, Never> {
        Task.detached(priority: .background) { [weak self] in
            for await update in Transaction.updates {
                switch update {
                case .verified(let transaction):
                    await transaction.finish()
                    if transaction.productID == productID, let self {
                        let updated = await self.currentProEntitlement(productID: productID)
                        await onEntitlementChanged(updated)
                    }
                case .unverified(let transaction, _):
                    if transaction.productID == productID {
                        AppLogger.error("Unverified transaction update ignored for \(productID)", category: .store)
                        await onEntitlementChanged(
                            VerifiedEntitlementState(
                                hasActiveProEntitlement: false,
                                hasUnverifiedEntitlement: true
                            )
                        )
                    }
                }
            }
        }
    }
}

final class EntitlementManager: ObservableObject {
    nonisolated static let proProductID = "com.qwe8881.ShotTracerMVP.pro"
    nonisolated static let defaultFreeDailyLimit = 5

    private enum StorageKey {
        static let cachedProUnlocked = "entitlement.cachedProUnlocked"
        static let dailyShotDateKey = "entitlement.dailyShotDateKey"
        static let dailyShotCount = "entitlement.dailyShotCount"
        #if DEBUG
        static let debugProOverride = "entitlement.debugProOverride"
        #endif
    }

    @Published private(set) var isProUnlocked: Bool
    @Published private(set) var proProduct: StoreProductSummary?
    @Published private(set) var isLoadingProducts: Bool = false
    @Published private(set) var isPurchasing: Bool = false
    @Published private(set) var statusMessage: String?
    @Published private(set) var usedFreeShotsToday: Int = 0
    #if DEBUG
    @Published private(set) var isDebugProOverrideEnabled: Bool = false
    #endif

    let freeDailyLimit: Int
    private let userDefaults: UserDefaults
    private let storeClient: StoreKitClientProtocol
    private let calendar: Calendar
    private let nowProvider: () -> Date
    private var verifiedOrCachedProUnlocked: Bool
    private var updatesTask: Task<Void, Never>?

    var remainingFreeShotsToday: Int {
        if isProUnlocked { return Int.max }
        return max(0, freeDailyLimit - effectiveUsedShotsToday())
    }

    var canStartMeasurement: Bool {
        if isProUnlocked { return true }
        return effectiveUsedShotsToday() < freeDailyLimit
    }

    var canUse4KCapture: Bool {
        isProUnlocked
    }

    private func effectiveUsedShotsToday() -> Int {
        let todayKey = currentDayKey()
        let savedKey = userDefaults.string(forKey: StorageKey.dailyShotDateKey)
        guard savedKey == todayKey else { return 0 }
        return usedFreeShotsToday
    }

    init(
        freeDailyLimit: Int = EntitlementManager.defaultFreeDailyLimit,
        userDefaults: UserDefaults = .standard,
        storeClient: StoreKitClientProtocol = LiveStoreKitClient(),
        calendar: Calendar = .current,
        nowProvider: @escaping () -> Date = { Date() },
        autoStartTasks: Bool = true
    ) {
        self.freeDailyLimit = max(1, freeDailyLimit)
        self.userDefaults = userDefaults
        self.storeClient = storeClient
        self.calendar = calendar
        self.nowProvider = nowProvider
        let cachedPro = userDefaults.bool(forKey: StorageKey.cachedProUnlocked)
        self.verifiedOrCachedProUnlocked = cachedPro
        #if DEBUG
        let debugOverride = userDefaults.bool(forKey: StorageKey.debugProOverride)
        self.isDebugProOverrideEnabled = debugOverride
        self.isProUnlocked = cachedPro || debugOverride
        #else
        self.isProUnlocked = cachedPro
        #endif
        refreshDailyQuotaIfNeeded()

        if autoStartTasks {
            startListeningForTransactions()
            Task {
                await refreshEntitlementsAndProducts()
            }
        }
    }

    deinit {
        updatesTask?.cancel()
    }

    func startListeningForTransactions() {
        updatesTask?.cancel()
        updatesTask = storeClient.observeTransactionUpdates(
            productID: Self.proProductID
        ) { [weak self] state in
            self?.applyVerifiedEntitlementState(state)
        }
    }

    func refreshEntitlementsAndProducts() async {
        await refreshProducts()
        await refreshCurrentEntitlements()
    }

    func refreshProducts() async {
        isLoadingProducts = true
        defer { isLoadingProducts = false }
        do {
            let fetched = try await storeClient.fetchProducts(ids: [Self.proProductID])
            proProduct = fetched.first(where: { $0.id == Self.proProductID })
            if proProduct == nil {
                AppLogger.error("StoreKit returned empty products for \(Self.proProductID)", category: .store)
            }
        } catch {
            AppLogger.error("Failed to fetch StoreKit products: \(error.localizedDescription)", category: .store)
        }
    }

    func refreshCurrentEntitlements() async {
        let state = await storeClient.currentProEntitlement(productID: Self.proProductID)
        applyVerifiedEntitlementState(state)
    }

    @discardableResult
    func purchasePro() async -> Bool {
        guard !isPurchasing else { return false }
        isPurchasing = true
        statusMessage = nil
        defer { isPurchasing = false }

        do {
            let outcome = try await storeClient.purchase(productID: Self.proProductID)
            switch outcome {
            case .purchased:
                setProUnlocked(true)
                statusMessage = "MajorMeasure Pro が有効になりました！"
                AppLogger.info("Pro purchase verified and unlocked.", category: .store)
                return true
            case .userCancelled:
                return false
            case .pending:
                statusMessage = "購入承認待ちです（承認後に自動で有効化されます）。"
                return false
            case .failedVerification(let reason):
                setProUnlocked(false)
                statusMessage = reason
                return false
            }
        } catch {
            statusMessage = "購入処理に失敗しました: \(error.localizedDescription)"
            AppLogger.error("Pro purchase failed: \(error.localizedDescription)", category: .store)
            return false
        }
    }

    @discardableResult
    func restorePurchases() async -> Bool {
        guard !isPurchasing else { return false }
        isPurchasing = true
        statusMessage = nil
        defer { isPurchasing = false }

        do {
            let state = try await storeClient.syncAndRestore(productID: Self.proProductID)
            applyVerifiedEntitlementState(state)
            if state.hasActiveProEntitlement {
                statusMessage = "購入を復元しました。MajorMeasure Pro が有効です！"
                return true
            } else if state.hasUnverifiedEntitlement {
                statusMessage = "購入情報の署名検証に失敗しました。"
                return false
            } else {
                statusMessage = "復元できる購入履歴が見つかりませんでした。"
                return false
            }
        } catch {
            statusMessage = "購入の復元に失敗しました: \(error.localizedDescription)"
            AppLogger.error("Restore purchases failed: \(error.localizedDescription)", category: .store)
            return false
        }
    }

    /// 1ショットの計測が完了したときに呼び出す（Pro会員はカウント消費なし）。
    @discardableResult
    func recordCompletedMeasurement() -> Bool {
        refreshDailyQuotaIfNeeded()
        if isProUnlocked {
            return true
        }
        guard usedFreeShotsToday < freeDailyLimit else {
            return false
        }
        usedFreeShotsToday += 1
        userDefaults.set(usedFreeShotsToday, forKey: StorageKey.dailyShotCount)
        userDefaults.set(currentDayKey(), forKey: StorageKey.dailyShotDateKey)
        return true
    }

    func refreshDailyQuotaIfNeeded() {
        let todayKey = currentDayKey()
        let savedKey = userDefaults.string(forKey: StorageKey.dailyShotDateKey)
        if savedKey != todayKey {
            if usedFreeShotsToday != 0 {
                usedFreeShotsToday = 0
            }
            userDefaults.set(todayKey, forKey: StorageKey.dailyShotDateKey)
            userDefaults.set(0, forKey: StorageKey.dailyShotCount)
        } else {
            let persisted = max(0, userDefaults.integer(forKey: StorageKey.dailyShotCount))
            if usedFreeShotsToday != persisted {
                usedFreeShotsToday = persisted
            }
        }
    }

    func clearStatusMessage() {
        statusMessage = nil
    }

    #if DEBUG
    var debugRemainingFreeQuotaCount: Int {
        max(0, freeDailyLimit - effectiveUsedShotsToday())
    }

    func debugSetProOverride(_ enabled: Bool) {
        isDebugProOverrideEnabled = enabled
        userDefaults.set(enabled, forKey: StorageKey.debugProOverride)
        syncEffectiveProUnlocked()
        statusMessage = enabled
            ? "デバッグ用PROを有効化しました（無制限・4K解放）"
            : "デバッグ用PROをOFFにしました（無料枠モード）"
    }

    func debugResetDailyFreeShots() {
        usedFreeShotsToday = 0
        userDefaults.set(0, forKey: StorageKey.dailyShotCount)
        userDefaults.set(currentDayKey(), forKey: StorageKey.dailyShotDateKey)
        statusMessage = "本日の無料計測回数をリセットしました（残り\(freeDailyLimit) / \(freeDailyLimit)回）"
    }
    #endif

    private func applyVerifiedEntitlementState(_ state: VerifiedEntitlementState) {
        if state.hasActiveProEntitlement {
            setProUnlocked(true)
        } else if state.hasUnverifiedEntitlement {
            setProUnlocked(false)
            statusMessage = "購入情報の署名検証に失敗しました。"
        } else {
            setProUnlocked(false)
        }
    }

    private func setProUnlocked(_ unlocked: Bool) {
        verifiedOrCachedProUnlocked = unlocked
        userDefaults.set(unlocked, forKey: StorageKey.cachedProUnlocked)
        syncEffectiveProUnlocked()
    }

    private func syncEffectiveProUnlocked() {
        #if DEBUG
        let effective = verifiedOrCachedProUnlocked || isDebugProOverrideEnabled
        #else
        let effective = verifiedOrCachedProUnlocked
        #endif
        if isProUnlocked != effective {
            isProUnlocked = effective
        }
    }

    private func currentDayKey() -> String {
        let components = calendar.dateComponents([.year, .month, .day], from: nowProvider())
        let y = components.year ?? 2026
        let m = components.month ?? 1
        let d = components.day ?? 1
        return String(format: "%04d-%02d-%02d", y, m, d)
    }
}

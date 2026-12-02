import Foundation
import StoreKit
import Combine

@MainActor
class SubscriptionService: ObservableObject, SubscriptionServiceProtocol {
    
    // MARK: - Published Properties
    
    @Published private(set) var availableProducts: [Product] = []
    @Published private(set) var purchasedProducts: [Product] = []
    @Published private(set) var subscriptionStatus: SubscriptionStatus = .free
    @Published private(set) var currentTier: SubscriptionTier = .free
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?
    
    // MARK: - Private Properties
    
    private let authManager: AuthenticationManager
    private let supabaseService: SupabaseServiceProtocol
    private var updateListenerTask: Task<Void, Error>?
    private var cancellables = Set<AnyCancellable>()
    
    // Product IDs for StoreKit (must match App Store Connect)
    private let productIds: Set<String> = [
        "com.tabletnotes.premium.monthly",
        "com.tabletnotes.premium.annual"
    ]
    
    // MARK: - Initialization
    
    init(authManager: AuthenticationManager, supabaseService: SupabaseServiceProtocol) {
        self.authManager = authManager
        self.supabaseService = supabaseService
        
        setupObservers()
        startListeningForTransactions()
    }
    
    deinit {
        updateListenerTask?.cancel()
    }
    
    // MARK: - Setup
    
    private func setupObservers() {
        // Listen for auth state changes
        authManager.$authStatePublished
            .sink { [weak self] authState in
                Task { @MainActor in
                    await self?.handleAuthStateChange(authState)
                }
            }
            .store(in: &cancellables)
    }
    
    private func handleAuthStateChange(_ authState: AuthState) async {
        switch authState {
        case .authenticated(let user):
            await loadUserSubscriptionStatus(user)
            await loadProducts()
        case .unauthenticated:
            reset()
        default:
            break
        }
    }
    
    private func reset() {
        availableProducts = []
        purchasedProducts = []
        subscriptionStatus = .free
        currentTier = .free
        errorMessage = nil
    }
    
    // MARK: - Product Loading
    
    func loadProducts() async {
        isLoading = true
        errorMessage = nil
        
        do {
            let products = try await Product.products(for: productIds)
            
            // Sort products by price (ascending)
            availableProducts = products.sorted { product1, product2 in
                product1.price < product2.price
            }
            
            await loadPurchasedProducts()
            
        } catch {
            errorMessage = "Failed to load subscription options: \(error.localizedDescription)"
        }
        
        isLoading = false
    }
    
    private func loadPurchasedProducts() async {
        var purchased: [Product] = []
        var activeReconcile: (jws: String, transaction: Transaction, product: Product)?

        for await result in Transaction.currentEntitlements {
            do {
                let transaction = try await checkVerified(result)

                if let product = availableProducts.first(where: { $0.id == transaction.productID }) {
                    purchased.append(product)

                    let unexpired = transaction.revocationDate == nil
                        && (transaction.expirationDate == nil || transaction.expirationDate! > Date())
                    if unexpired {
                        activeReconcile = (result.jwsRepresentation, transaction, product)
                    }
                }
            } catch {
                print("Failed to verify transaction: \(error)")
            }
        }

        purchasedProducts = purchased

        // Reconcile the active entitlement with the backend so the server catches
        // up if an earlier purchase's verification didn't persist (backend was
        // unconfigured or down at purchase time). Skip when the profile already
        // reflects it, to avoid re-verifying on every launch.
        if let active = activeReconcile, !serverReflectsActiveEntitlement(active.product) {
            await updateUserSubscription(
                signedTransaction: active.jws,
                transaction: active.transaction,
                product: active.product
            )
        }

        await updateSubscriptionStatus()
    }

    /// Whether the persisted profile already reflects an active entitlement for
    /// the given product, so re-verification can be skipped this launch.
    private func serverReflectsActiveEntitlement(_ product: Product) -> Bool {
        guard let user = authManager.currentUser else { return false }
        return user.subscriptionStatusEnum == .active
            && user.subscriptionProductId == product.id
            && (user.subscriptionExpiry == nil || user.subscriptionExpiry! > Date())
    }
    
    // MARK: - Purchase Flow
    
    func purchase(_ product: Product) async -> Bool {
        isLoading = true
        errorMessage = nil
        
        do {
            // Bind the purchase to the signed-in account. The backend rejects a
            // transaction whose appAccountToken doesn't match the authenticated
            // user, preventing cross-account replay of a signed transaction.
            var options: Set<Product.PurchaseOption> = []
            if let userId = authManager.currentUser?.id {
                options.insert(.appAccountToken(userId))
            }
            let result = try await product.purchase(options: options)

            switch result {
            case .success(let verification):
                let transaction = try await checkVerified(verification)

                // Update user subscription in database (verified server-side)
                await updateUserSubscription(
                    signedTransaction: verification.jwsRepresentation,
                    transaction: transaction,
                    product: product
                )
                
                // Finish the transaction
                await transaction.finish()
                
                // Reload purchased products
                await loadPurchasedProducts()
                
                isLoading = false
                return true
                
            case .userCancelled:
                errorMessage = "Purchase cancelled"
                isLoading = false
                return false
                
            case .pending:
                errorMessage = "Purchase is pending approval"
                isLoading = false
                return false
                
            @unknown default:
                errorMessage = "Unknown purchase result"
                isLoading = false
                return false
            }
            
        } catch {
            errorMessage = "Purchase failed: \(error.localizedDescription)"
            isLoading = false
            return false
        }
    }
    
    // MARK: - Restore Purchases
    
    func restorePurchases() async -> Bool {
        isLoading = true
        errorMessage = nil
        
        do {
            try await AppStore.sync()
            await loadPurchasedProducts()
            
            if purchasedProducts.isEmpty {
                errorMessage = "No previous purchases found"
                isLoading = false
                return false
            } else {
                isLoading = false
                return true
            }
            
        } catch {
            errorMessage = "Failed to restore purchases: \(error.localizedDescription)"
            isLoading = false
            return false
        }
    }
    
    // MARK: - Transaction Monitoring
    
    private func startListeningForTransactions() {
        updateListenerTask = Task.detached { [weak self] in
            for await result in Transaction.updates {
                do {
                    let transaction = try await self?.checkVerified(result)
                    let signedTransaction = result.jwsRepresentation

                    await MainActor.run { [weak self] in
                        Task {
                            await self?.handleTransaction(transaction, signedTransaction: signedTransaction)
                        }
                    }
                } catch {
                    print("Transaction verification failed: \(error)")
                }
            }
        }
    }
    
    private func handleTransaction(_ transaction: Transaction?, signedTransaction: String?) async {
        guard let transaction = transaction, let signedTransaction = signedTransaction else { return }

        // Find the product for this transaction
        if let product = availableProducts.first(where: { $0.id == transaction.productID }) {
            await updateUserSubscription(
                signedTransaction: signedTransaction,
                transaction: transaction,
                product: product
            )
        }

        await loadPurchasedProducts()
        await transaction.finish()
    }
    
    // MARK: - Subscription Status Management
    
    private func loadUserSubscriptionStatus(_ user: User) async {
        currentTier = user.subscriptionTierEnum
        subscriptionStatus = user.subscriptionStatusEnum
    }
    
    private func updateSubscriptionStatus() async {
        guard let user = authManager.currentUser else { return }
        
        // Check if any purchased products are still active
        var activeSubscription: Product?
        var latestExpiry: Date?
        
        for product in purchasedProducts {
            if let subscription = product.subscription {
                for await result in Transaction.currentEntitlements {
                    do {
                        let transaction = try await checkVerified(result)
                        
                        if transaction.productID == product.id {
                            // Check if subscription is still valid
                            if let expirationDate = transaction.expirationDate,
                               expirationDate > Date() {
                                activeSubscription = product
                                
                                if latestExpiry == nil || expirationDate > latestExpiry! {
                                    latestExpiry = expirationDate
                                }
                            }
                        }
                    } catch {
                        print("Failed to verify entitlement: \(error)")
                    }
                }
            }
        }
        
        // Update status based on active subscriptions
        if let activeProduct = activeSubscription {
            if let plan = SubscriptionPlan.allPlans.first(where: { $0.productId == activeProduct.id }) {
                currentTier = plan.tier
                subscriptionStatus = .active
            }
        } else {
            currentTier = .free
            subscriptionStatus = .free
        }
        UsageEntitlementSync.apply(currentTier.rawValue)
    }
    
    private func updateUserSubscription(signedTransaction: String, transaction: Transaction, product: Product) async {
        guard let user = authManager.currentUser else { return }

        do {
            // Persist via the backend, which verifies the signed transaction
            // with Apple and returns the authoritative entitlement. The client
            // never asserts its own tier — that would let anyone self-grant
            // premium (TAB-47, protects the TAB-37 server-side tier checks).
            let verified = try await supabaseService.verifyPurchase(
                signedTransaction: signedTransaction
            )

            user.subscriptionTier = verified.subscriptionTier
            UsageEntitlementSync.apply(user.subscriptionTier)
            user.subscriptionStatus = verified.subscriptionStatus
            user.subscriptionProductId = verified.subscriptionProductId ?? product.id
            user.subscriptionPurchaseDate = Self.parseISODate(verified.subscriptionPurchaseDate) ?? transaction.purchaseDate
            user.subscriptionExpiry = Self.parseISODate(verified.subscriptionExpiry) ?? transaction.expirationDate
            user.subscriptionRenewalDate = Self.parseISODate(verified.subscriptionRenewalDate) ?? transaction.expirationDate

            if user.shouldResetMonthlyUsage() {
                user.resetMonthlyUsage()
            }

            currentTier = user.subscriptionTierEnum
            subscriptionStatus = user.subscriptionStatusEnum
        } catch {
            // Leave local state unchanged on failure. StoreKit will resurface
            // the entitlement via Transaction.updates / currentEntitlements, so
            // verification is retried on the next purchase event or app launch.
            print("[SubscriptionService] Failed to verify/persist purchase: \(error)")
        }
    }

    /// Parses an ISO-8601 timestamp from the backend, tolerating the fractional
    /// seconds that `Date.toISOString()` emits.
    private static func parseISODate(_ string: String?) -> Date? {
        guard let string else { return nil }
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFractional.date(from: string) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: string)
    }
    
    // MARK: - Helper Methods
    
    private func checkVerified<T>(_ result: VerificationResult<T>) async throws -> T {
        switch result {
        case .unverified:
            throw SubscriptionError.unverifiedTransaction
        case .verified(let safe):
            return safe
        }
    }
    
    // MARK: - Public Utility Methods
    
    func getProduct(for plan: SubscriptionPlan) -> Product? {
        return availableProducts.first { $0.id == plan.productId }
    }
    
    func isProductPurchased(_ product: Product) -> Bool {
        return purchasedProducts.contains { $0.id == product.id }
    }
    
    func hasActiveSubscription() -> Bool {
        return subscriptionStatus == .active && currentTier != .free
    }
    
    func getFormattedPrice(for product: Product) -> String {
        return product.displayPrice
    }
    
    func getSubscriptionPeriod(for product: Product) -> String {
        guard let subscription = product.subscription else { return "" }
        
        let period = subscription.subscriptionPeriod
        let unit = period.unit
        let value = period.value
        
        switch unit {
        case .day:
            return value == 1 ? "Daily" : "\(value) days"
        case .week:
            return value == 1 ? "Weekly" : "\(value) weeks"
        case .month:
            return value == 1 ? "Monthly" : "\(value) months"
        case .year:
            return value == 1 ? "Annual" : "\(value) years"
        @unknown default:
            return "Unknown"
        }
    }
    
    // MARK: - Usage Tracking
    
    func incrementRecordingCount() {
        guard let user = authManager.currentUser else { return }
        
        if user.shouldResetMonthlyUsage() {
            user.resetMonthlyUsage()
        }
        
        user.monthlyRecordingCount += 1
        
        // Update in database
        Task {
            try? await supabaseService.updateUserProfile(user)
        }
    }
    
    func incrementRecordingMinutes(_ minutes: Int) {
        guard let user = authManager.currentUser else { return }
        
        if user.shouldResetMonthlyUsage() {
            user.resetMonthlyUsage()
        }
        
        user.monthlyRecordingMinutes += minutes
        
        // Update in database
        Task {
            try? await supabaseService.updateUserProfile(user)
        }
    }
    
    func incrementStorageUsage(_ gigabytes: Double) {
        guard let user = authManager.currentUser else { return }
        
        user.currentStorageUsedGB += gigabytes
        
        // Update in database
        Task {
            try? await supabaseService.updateUserProfile(user)
        }
    }
    
    func incrementExportCount() {
        guard let user = authManager.currentUser else { return }
        
        if user.shouldResetMonthlyUsage() {
            user.resetMonthlyUsage()
        }
        
        user.monthlyExportCount += 1
        
        // Update in database
        Task {
            try? await supabaseService.updateUserProfile(user)
        }
    }
}

// MARK: - Subscription Errors

enum SubscriptionError: LocalizedError {
    case unverifiedTransaction
    case productNotFound
    case purchaseFailed
    case restoreFailed
    
    var errorDescription: String? {
        switch self {
        case .unverifiedTransaction:
            return "Transaction could not be verified"
        case .productNotFound:
            return "Subscription product not found"
        case .purchaseFailed:
            return "Purchase failed"
        case .restoreFailed:
            return "Failed to restore purchases"
        }
    }
}
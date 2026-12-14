import AppKit
import Foundation
import Observation
import OSLog
import PulseCore
import PulseUI

@MainActor
@Observable
final class AppState {
    private static let longbridgeLogger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "app.pulse.mac",
        category: "LongbridgeAccess"
    )
    private static let longbridgeAccessSnapshotKey = "pulse.longbridge.quoteAccess.v1"

    let settings: AppSettings
    let onboarding: OnboardingState
    let watchlist: WatchlistStore
    let sharedWatchlist: SharedWatchlist
    let intradayT: IntradayTBoardStore
    let panorama = PanoramaData()
    let folderSync: FolderSyncController
    @ObservationIgnored private(set) var cloudSync: MacCloudSyncBinding?
    private(set) var cloudSyncConfigurationError: String?
    private(set) var cloudSyncRequested = false
    @ObservationIgnored private var cloudSyncDefaults: UserDefaults?
    let market: MarketStore
    let planAlerts: PlanAlertController
    let localBackups: LocalBackupController
    let sectorLimits: SectorLimitSettings
    let poolBudgets: PoolBudgetSettings
    let tradingEvents: TradingEventsController
    let marketContexts: FuyaoContextStore
    var pendingPlanAlertTarget: BrokerageAlertTarget?
    var pendingPoolPlanID: UUID?
    var pendingJournalTransactionID: UUID?
    let engine: RefreshEngine
    let isMainWindowDemo: Bool
    @ObservationIgnored private let isOfflinePreview: Bool
    @ObservationIgnored let provider: CompositeProvider
    @ObservationIgnored lazy var detailMarketData = DetailMarketDataController(
        provider: provider,
        engine: engine,
        market: market,
        watchlist: watchlist,
        isDemo: isOfflinePreview,
        onQuote: { [weak self] quote in
            self?.ingestStreamedQuote(quote)
        },
        onInterestsChanged: { [weak self] symbols in
            self?.detailInterestedSymbols = symbols
            self?.restartWatchlistStream()
        }
    )
    @ObservationIgnored let binance: BinanceProvider
    @ObservationIgnored let longbridge: LongbridgeProvider
    @ObservationIgnored let fuyao: FuyaoProvider
    @ObservationIgnored lazy var tradingDays = TradingDayCalibrationController(
        provider: fuyao,
        available: { [weak self] in self?.fuyaoResearchAvailable == true }
    )
    @ObservationIgnored lazy var research = FuyaoResearchController(
        provider: fuyao,
        available: { [weak self] in self?.fuyaoResearchAvailable == true }
    )
    var fuyaoResearchAvailable: Bool {
        !isOfflinePreview && fuyaoConfigured && isProviderEnabled(FuyaoProvider.providerID)
    }
    @ObservationIgnored let longbridgeOAuth: LongbridgeOAuthAuthenticator
    @ObservationIgnored private(set) var agentCommands: AgentWatchlistCommands?
    private(set) var agentServer: MCPAgentServer?

    enum LongbridgeAuthState {
        case none
        case apiKey
        case oauth
    }

    /// Which Longbridge auth mode is active; `.none` keeps the provider out of routing
    /// regardless of the user's enable toggle.
    private(set) var longbridgeAuthState: LongbridgeAuthState
    var longbridgeConfigured: Bool { longbridgeAuthState != .none }
    /// Whether a Fuyao API key is saved; `.none` keeps the provider out of routing
    /// regardless of the user's enable toggle.
    private(set) var fuyaoConfigured: Bool
    private(set) var longbridgeConnectionStatus: LongbridgeConnectionStatus = .disconnected
    private(set) var longbridgeQuoteAccess: [Market: LongbridgeQuoteAccess] = [:]
    private(set) var longbridgeDelayedMarkets: Set<Market> = []
    private(set) var longbridgeDowngradedMarkets: Set<Market> = []
    /// OAuth client id of the stored authorization, shown in settings so the user can
    /// match this install against Longbridge's authorization-management list before
    /// revoking anything there.
    private(set) var longbridgeOAuthClientID: String?
    @ObservationIgnored private var longbridgeOAuthFingerprint: String?
    var longbridgeHasDelayedQuoteAccess: Bool { !longbridgeDelayedMarkets.isEmpty }
    var longbridgeNeedsAuthorizationRefresh: Bool {
        longbridgeAuthState == .oauth && longbridgeHasDelayedQuoteAccess
    }
    @ObservationIgnored private var isUpdatingLongbridgeAuth = false

    private(set) var rotationIndex = 0
    @ObservationIgnored private var rotationTask: Task<Void, Never>?

    var palette: ChangePalette { ChangePalette(redUp: settings.redUp) }

    init() {
        #if DEBUG
        let isMainWindowDemo = CommandLine.arguments.contains("--main-window-demo")
        let isDetailMarketSelfTest = CommandLine.arguments.contains("--detail-market-selftest")
        let isOfflinePreview = isMainWindowDemo || isDetailMarketSelfTest
        // `--onboarding-demo` rehearses a pristine first launch: every store reads a
        // throwaway suite that is wiped on the way in, so the developer container's
        // real data is neither shown nor touched.
        let storeDefaults: UserDefaults
        if isOfflinePreview,
           let demo = UserDefaults(suiteName: MainWindowDemo.userDefaultsSuite) {
            demo.removePersistentDomain(forName: MainWindowDemo.userDefaultsSuite)
            storeDefaults = demo
        } else if CommandLine.arguments.contains("--onboarding-demo"),
           let demo = UserDefaults(suiteName: "app.pulse.mac.demo") {
            demo.removePersistentDomain(forName: "app.pulse.mac.demo")
            storeDefaults = demo
        } else {
            storeDefaults = .standard
        }
        #else
        let isMainWindowDemo = false
        let isOfflinePreview = false
        let storeDefaults = UserDefaults.standard
        #endif
        self.isMainWindowDemo = isMainWindowDemo
        self.isOfflinePreview = isOfflinePreview
        let settings = AppSettings(defaults: storeDefaults)
        // Before WatchlistStore: its first load persists an empty snapshot, which would
        // make every install look like an upgrade to the fresh-install check.
        let onboarding = OnboardingState(defaults: storeDefaults)
        let watchlist = WatchlistStore(defaults: storeDefaults)
        let market = MarketStore()
        let sectorLimits = SectorLimitSettings(defaults: storeDefaults)
        // Image-rendering self-tests do not need live credentials. Skipping Keychain access
        // also keeps the headless test from waiting on an authorization prompt.
        let authContext: StoredLongbridgeAuth = isOfflinePreview
            || CommandLine.arguments.contains("--share-selftest")
            ? StoredLongbridgeAuth(auth: nil, state: .none)
            : Self.loadLongbridgeAuth()
        let auth = authContext.auth
        let authState = authContext.state
        let longbridge = LongbridgeProvider(auth: auth)
        let fuyaoKey = isOfflinePreview || CommandLine.arguments.contains("--share-selftest")
            ? nil
            : ProviderCredentialStore.load(providerID: FuyaoProvider.providerID)?["apiKey"]
        let fuyao = FuyaoProvider(apiKey: fuyaoKey)
        let binance = BinanceProvider()
        let providers: [any QuoteProvider] = [longbridge, fuyao, binance, TencentProvider(), NaverProvider(), YahooProvider(), SinaProvider(),
                                              ShanghaiGoldExchangeProvider(), EastmoneyProvider(), ThsSectorProvider()]
        var disabledIDs = settings.disabledProviderIDs
        if authState == .none { disabledIDs.insert(LongbridgeProvider.providerID) }
        if fuyaoKey == nil { disabledIDs.insert(FuyaoProvider.providerID) }
        if isOfflinePreview { disabledIDs.formUnion(providers.map { $0.descriptor.id }) }
        let provider = CompositeProvider(providers: providers,
                                         disabledIDs: disabledIDs, conserveFuyao: true)
        self.settings = settings
        self.onboarding = onboarding
        self.watchlist = watchlist
        let sharedWatchlist = SharedWatchlist(store: watchlist, defaults: storeDefaults)
        self.sharedWatchlist = sharedWatchlist
        let intradayT = IntradayTBoardStore(defaults: storeDefaults, watchlist: watchlist, shared: sharedWatchlist)
        self.intradayT = intradayT
        let folderSync = FolderSyncController(store: watchlist, board: intradayT, defaults: storeDefaults)
        self.folderSync = folderSync
        self.cloudSyncDefaults = storeDefaults
        self.cloudSyncRequested = storeDefaults.bool(forKey: "pulse.cloudSync.enabled")
        self.market = market
        self.planAlerts = PlanAlertController(
            store: watchlist, market: market, defaults: storeDefaults,
            isOffline: isOfflinePreview || CommandLine.arguments.contains { $0.contains("selftest") },
            sectorLimits: sectorLimits
        )
        self.localBackups = LocalBackupController(
            store: watchlist, board: intradayT,
            backupStore: isMainWindowDemo
                ? LocalBackupStore(
                    bundleIdentifier: "pulse-demo-\(UUID())",
                    applicationSupportURL: FileManager.default.temporaryDirectory
                )
                : LocalBackupStore(bundleIdentifier: Bundle.main.bundleIdentifier ?? "app.pulse.mac"),
            defaults: storeDefaults,
            isAvailable: (!isOfflinePreview || isMainWindowDemo)
                && !CommandLine.arguments.contains { $0.contains("selftest") }
        ) { snapshot in
            guard !folderSync.isSyncing, folderSync.conflictSummaries.isEmpty, folderSync.boardConflicts.isEmpty else {
                throw NSError(domain: "PulseBackup", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "请等待同步完成并处理同步冲突后再恢复备份。"
                ])
            }
            try watchlist.restoreBackup(snapshot)
        }
        self.provider = provider
        self.sectorLimits = sectorLimits
        self.poolBudgets = PoolBudgetSettings(defaults: storeDefaults, accountID: watchlist.activeBrokerageAccountID)
        self.tradingEvents = TradingEventsController(defaults: storeDefaults)
        self.marketContexts = FuyaoContextStore(defaults: storeDefaults)
        self.binance = binance
        self.longbridge = longbridge
        self.fuyao = fuyao
        self.fuyaoConfigured = fuyaoKey != nil
        self.longbridgeAuthState = authState
        self.longbridgeOAuthClientID = authContext.clientID
        self.longbridgeOAuthFingerprint = authContext.clientFingerprint
        // Distinct registration names keep the two clients tellable-apart in
        // Longbridge's authorization-management list; a user once revoked the active
        // production grant because both entries were just called "Pulse". Existing
        // registrations keep their original name until they re-register.
        self.longbridgeOAuth = LongbridgeOAuthAuthenticator(
            redirectScheme: Bundle.main.bundleIdentifier ?? "app.pulse.mac",
            clientName: AppBrand.displayName
        )
        self.engine = RefreshEngine(provider: provider, store: market, watchlist: watchlist,
                                    pollOverrides: settings.providerPollIntervals)
        self.liveStreaming = false
        #if DEBUG
        if isMainWindowDemo {
            MainWindowDemo.seed(state: self)
            localBackups.createManualBackup()
        }
        #endif
        if !CommandLine.arguments.contains(where: { $0.contains("selftest") }) {
            // Preserve a verified pre-migration backup before enabling account data.
            if !watchlist.brokerageAccountsEnabled,
               isOfflinePreview || localBackups.createManualBackup() {
                watchlist.enableBrokerageAccounts()
            }
            _ = preparePositionAllocations()
            let pending = watchlist.brokeragePortfolio(for: .unassigned)
            let hasRecordedOwnership = (pending.items + pending.retainedHistoryItems).contains { item in
                item.transactions.contains { transaction in
                    transaction.brokerageAccountID.map { $0 != .unassigned } ?? false
                }
            }
            if hasRecordedOwnership, isOfflinePreview || localBackups.createManualBackup() {
                _ = watchlist.repairExplicitBrokerageOwnership()
            }
        }
        if watchlist.brokerageAccountsEnabled {
            let migrationAccounts = Set(BrokerageAccountID.allCases.filter { watchlist.brokerageSettings(for: $0) == nil })
            poolBudgets.attach(to: watchlist, migrating: migrationAccounts)
            sectorLimits.attach(to: watchlist, migrating: migrationAccounts)
            poolBudgets.selectBrokerageAccount(watchlist.activeBrokerageAccountID)
            sectorLimits.selectBrokerageAccount(watchlist.activeBrokerageAccountID)
            for id in migrationAccounts where watchlist.brokerageSettings(for: id) == nil {
                _ = watchlist.setBrokerageSettings(.init(), for: id)
            }
            if !migrationAccounts.isEmpty { localBackups.createManualBackup() }
        }
        if !isOfflinePreview { engine.start() }
        let isSelfTestMode = CommandLine.arguments.contains { $0.contains("selftest") }
        planAlerts.onOpen = { [weak self] target in self?.pendingPlanAlertTarget = target }
        if !isSelfTestMode && !isOfflinePreview { planAlerts.start() }
        if !isSelfTestMode && !isOfflinePreview {
            if storeDefaults.bool(forKey: "pulse.cloudSync.enabled") {
                let containerID = (Bundle.main.object(forInfoDictionaryKey: "FFFCloudKitContainerIdentifier") as? String) ?? ""
                if folderSync.isConfigured {
                    cloudSyncConfigurationError = "现有文件夹同步仍在使用；请先备份并确认迁移，不能同时启用两套主同步。"
                } else if containerID.isEmpty || containerID.hasPrefix("$(") {
                    cloudSyncConfigurationError = "当前构建未配置已授权的 CloudKit 容器，仍保持本机模式。"
                } else {
                    do {
                        let binding = try MacCloudSyncBinding(store: watchlist, containerID: containerID)
                        cloudSync = binding
                        folderSync.cloudSyncActive = true
                        binding.start(store: watchlist)
                    } catch { cloudSyncConfigurationError = error.localizedDescription }
                }
            }
            if cloudSync == nil { folderSync.start() }
            panorama.start(self)
        }
        if !isOfflinePreview { startRotation() }
        if !isOfflinePreview { startMenuBarClock() }
        observeMenuTracking()
        marketContexts.initialize(snapshot: watchlist.syncSnapshot(), enabled: fuyaoResearchAvailable)
        watchlist.onLocalLedgerChange = { [weak self] snapshot in
            guard let self else { return }
            self.marketContexts.observe(snapshot) { key, date in
                self.research.captureContext(for: key, at: date)
            }
        }
        // Image-rendering self-tests must not touch the Keychain (the MCP token
        // lives there), so they run without the agent endpoint entirely.
        if !CommandLine.arguments.contains("--share-selftest") && !isOfflinePreview {
            let commands = AgentWatchlistCommands(store: watchlist, market: market, searcher: self)
            let server = MCPAgentServer(commands: commands) { [weak self] in
                self?.engine.poke()
            }
            agentCommands = commands
            agentServer = server
            if settings.mcpEnabled { server.start() }
        }
        if !isOfflinePreview,
           !disabledIDs.contains(BinanceProvider.providerID),
           !CommandLine.arguments.contains("--share-selftest") {
            Task { try? await binance.refreshSymbolCatalogIfNeeded() }
        }
        if !isOfflinePreview {
            Task { [weak self, longbridge] in
                let updates = await longbridge.connectionStatusUpdates()
                for await status in updates {
                    guard let self else { return }
                    self.longbridgeConnectionStatus = status
                    if status == .connected, !self.isUpdatingLongbridgeAuth {
                        await self.refreshLongbridgeQuoteAccess()
                    }
                }
            }
        }
    }

    /// OAuth tokens win over pasted API-key credentials when both exist.
    private struct StoredLongbridgeAuth {
        let auth: LongbridgeAuth?
        let state: LongbridgeAuthState
        var clientID: String? = nil
        var clientFingerprint: String? = nil
    }

    private static func loadLongbridgeAuth() -> StoredLongbridgeAuth {
        if let tokens = LongbridgeCredentialStore.loadOAuthTokens() {
            return StoredLongbridgeAuth(auth: .oauth(Self.makeOAuthSession(tokens)), state: .oauth,
                clientID: tokens.clientID, clientFingerprint: tokens.clientFingerprint)
        }
        if let credentials = LongbridgeCredentialStore.load(), credentials.isComplete {
            return StoredLongbridgeAuth(auth: .apiKey(credentials), state: .apiKey)
        }
        return StoredLongbridgeAuth(auth: nil, state: .none)
    }

    /// Save and read back an independent snapshot before classifying legacy holdings.
    @discardableResult
    func preparePositionAllocations() -> Bool {
        let snapshot = watchlist.syncSnapshot()
        let needsInitialization = snapshot.allAccountItems.contains {
            $0.supportsPosition && $0.positionQuantity > 0 && $0.positionAllocation == nil
        }
        guard needsInitialization else { return true }
        guard isMainWindowDemo || localBackups.createManualBackup() else { return false }
        let accounts = watchlist.brokerageAccountsEnabled ? BrokerageAccountID.allCases : [watchlist.activeBrokerageAccountID]
        for account in accounts {
            watchlist.withBrokerageAccount(account) { watchlist.initializePositionAllocations() }
        }
        return true
    }

    /// Refresh tokens rotate on every refresh; the session persists each rotation to the
    /// Keychain immediately so the chain survives relaunches.
    private static func makeOAuthSession(_ tokens: LongbridgeOAuthTokens) -> LongbridgeOAuthSession {
        LongbridgeOAuthSession(tokens: tokens) { rotated in
            try? LongbridgeCredentialStore.saveOAuthTokens(rotated)
        }
    }

    // MARK: - Provider toggles

    var providerDescriptors: [ProviderDescriptor] { provider.registeredDescriptors }

    func isProviderEnabled(_ id: String) -> Bool {
        !settings.disabledProviderIDs.contains(id)
    }

    func setProvider(_ id: String, enabled: Bool) {
        guard !isOfflinePreview else { return }
        if enabled {
            settings.disabledProviderIDs.remove(id)
        } else {
            settings.disabledProviderIDs.insert(id)
        }
        applyProviderAvailability()
        if id == FuyaoProvider.providerID { research.reset() }
        if enabled, id == BinanceProvider.providerID {
            Task { try? await binance.refreshSymbolCatalogIfNeeded() }
        }
        if !enabled, id == LongbridgeProvider.providerID {
            Task { await longbridge.resetConnection() }
        }
    }

    /// User intent (enable toggles) combined with configuration state: an unconfigured
    /// BYOK source never participates in routing.
    private func effectiveDisabledIDs() -> Set<String> {
        var ids = settings.disabledProviderIDs
        if !longbridgeConfigured { ids.insert(LongbridgeProvider.providerID) }
        if !fuyaoConfigured { ids.insert(FuyaoProvider.providerID) }
        return ids
    }

    /// Which settings list a provider belongs to, derived from its declared
    /// credential fields: BYOK sources are accounts, the rest are built-ins.
    func providerListKind(for id: String) -> ProviderListKind {
        let descriptor = providerDescriptors.first { $0.id == id }
        return (descriptor?.credentials.isEmpty ?? true) ? .builtin : .accounts
    }

    /// Whether a BYOK source has the credentials it needs; always true for keyless sources.
    func isProviderConfigured(_ id: String) -> Bool {
        switch id {
        case LongbridgeProvider.providerID: longbridgeConfigured
        case FuyaoProvider.providerID: fuyaoConfigured
        default: true
        }
    }

    private func applyProviderAvailability() {
        marketContexts.availabilityChanged(snapshot: watchlist.syncSnapshot(), enabled: fuyaoResearchAvailable)
        let ids = effectiveDisabledIDs()
        Task {
            await provider.setDisabled(ids)
            engine.poke()
            // A push subscription checks availability only when it starts, so an
            // already-running stream would keep delivering from a source the user
            // just turned off — resubscribe against the new availability.
            if isAnyHostVisible || !detailInterestedSymbols.isEmpty { restartWatchlistStream() }
        }
    }

    // MARK: - Longbridge auth

    /// Runs the browser OAuth flow end to end: authorize → validate against the live
    /// gateway → persist. A failed attempt rolls back to whatever auth was active before.
    func connectLongbridgeOAuth() async throws {
        guard !isOfflinePreview else { throw CancellationError() }
        let tokens = try await longbridgeOAuth.authorize { url in
            Task { @MainActor in NSWorkspace.shared.open(url) }
        }
        isUpdatingLongbridgeAuth = true
        defer { isUpdatingLongbridgeAuth = false }
        try await activate(auth: .oauth(Self.makeOAuthSession(tokens)))
        try LongbridgeCredentialStore.saveOAuthTokens(tokens)
        LongbridgeCredentialStore.clear() // OAuth replaces any pasted API-key credentials
        longbridgeAuthState = .oauth
        longbridgeOAuthClientID = tokens.clientID
        longbridgeOAuthFingerprint = tokens.clientFingerprint
        // Connecting is the strongest possible "turn this on" signal — flip the
        // switch that was locked off while unconfigured.
        setProvider(LongbridgeProvider.providerID, enabled: true)
        await refreshLongbridgeQuoteAccess()
    }

    /// Forwards `bundleid://oauth/callback?...` URLs from the system to the pending flow.
    func handleOAuthCallback(_ url: URL) {
        guard !isOfflinePreview else { return }
        Task { _ = await longbridgeOAuth.handleCallback(url) }
    }

    /// Validates against the live gateway before persisting; invalid credentials are rolled
    /// back so a previously working configuration is never destroyed by a failed edit.
    func saveLongbridgeCredentials(_ credentials: LongbridgeCredentials) async throws {
        guard !isOfflinePreview else { throw CancellationError() }
        isUpdatingLongbridgeAuth = true
        defer { isUpdatingLongbridgeAuth = false }
        try await activate(auth: .apiKey(credentials))
        try LongbridgeCredentialStore.save(credentials)
        LongbridgeCredentialStore.clearOAuthTokens() // manual credentials replace OAuth
        longbridgeAuthState = .apiKey
        longbridgeOAuthClientID = nil
        longbridgeOAuthFingerprint = nil
        setProvider(LongbridgeProvider.providerID, enabled: true)
        await refreshLongbridgeQuoteAccess()
    }

    private func activate(auth: LongbridgeAuth) async throws {
        await longbridge.updateAuth(auth)
        do {
            try await longbridge.validateConnection()
        } catch {
            await longbridge.updateAuth(Self.loadLongbridgeAuth().auth)
            throw error
        }
    }

    // MARK: - Fuyao auth

    /// Validates the key against the live service before persisting; an invalid key is
    /// rolled back so a previously working configuration is never destroyed by a failed edit.
    func saveFuyaoAPIKey(_ key: String) async throws {
        guard !isOfflinePreview else { throw CancellationError() }
        research.reset()
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        await fuyao.updateAPIKey(trimmed)
        do {
            try await fuyao.validateConnection()
        } catch {
            await fuyao.updateAPIKey(ProviderCredentialStore.load(providerID: FuyaoProvider.providerID)?["apiKey"])
            throw error
        }
        try ProviderCredentialStore.save(["apiKey": trimmed], providerID: FuyaoProvider.providerID)
        fuyaoConfigured = true
        // Connecting is the strongest possible "turn this on" signal.
        setProvider(FuyaoProvider.providerID, enabled: true)
    }

    func clearFuyaoAPIKey() {
        research.reset()
        guard !isOfflinePreview else { return }
        ProviderCredentialStore.clear(providerID: FuyaoProvider.providerID)
        fuyaoConfigured = false
        Task { await fuyao.updateAPIKey(nil) }
        applyProviderAvailability()
    }

    func clearLongbridgeCredentials() {
        guard !isOfflinePreview else { return }
        LongbridgeCredentialStore.clear()
        LongbridgeCredentialStore.clearOAuthTokens()
        longbridgeAuthState = .none
        longbridgeQuoteAccess = [:]
        longbridgeDelayedMarkets = []
        longbridgeDowngradedMarkets = []
        longbridgeOAuthClientID = nil
        longbridgeOAuthFingerprint = nil
        Task {
            await longbridge.updateAuth(nil)
        }
        applyProviderAvailability()
    }

    /// Retries only the market-data transport. OAuth credentials stay intact, and the
    /// provider's circuit breaker is cleared so the request is not delayed by cooldown.
    func retryLongbridgeConnection() {
        guard !isOfflinePreview else { return }
        guard longbridgeConfigured, isProviderEnabled(LongbridgeProvider.providerID) else { return }
        Task {
            await longbridge.resetConnection()
            await provider.resetHealth(LongbridgeProvider.providerID)
            engine.poke()
            if isAnyHostVisible || !detailInterestedSymbols.isEmpty { restartWatchlistStream() }
        }
    }

    /// Reads the package list from the live SDK context and remembers the best
    /// access previously negotiated by this OAuth client. A downgrade is surfaced
    /// to the user but never destroys credentials or starts OAuth automatically.
    private func refreshLongbridgeQuoteAccess() async {
        guard longbridgeConfigured else { return }
        do {
            let packages = try await longbridge.quotePackages()
            guard !packages.isEmpty else { return }

            let markets: [Market] = [.us, .hk, .sh, .sz]
            let current = Dictionary(uniqueKeysWithValues: markets.map {
                ($0, LongbridgeProvider.quoteAccess(for: $0, packages: packages))
            })
            longbridgeQuoteAccess = current
            longbridgeDelayedMarkets = Set(current.compactMap { market, access in
                access == .delayed ? market : nil
            })

            let packageKeys = packages.map(\.key).filter { !$0.isEmpty }.sorted()
            guard let fingerprint = longbridgeOAuthFingerprint else {
                longbridgeDowngradedMarkets = []
                Self.longbridgeLogger.notice(
                    "Quote access packages=\(packageKeys.joined(separator: ","), privacy: .public) auth=api-key"
                )
                return
            }

            let prior = Self.loadLongbridgeAccessSnapshot()
            let priorAccess = prior?.clientFingerprint == fingerprint ? prior?.bestAccess ?? [:] : [:]
            longbridgeDowngradedMarkets = Set(markets.filter {
                priorAccess[$0.rawValue] == .realtime && current[$0] == .delayed
            })

            var bestAccess = priorAccess
            for (market, access) in current where access != .unknown {
                if access == .realtime || bestAccess[market.rawValue] == nil {
                    bestAccess[market.rawValue] = access
                }
            }
            Self.saveLongbridgeAccessSnapshot(LongbridgeAccessSnapshot(
                clientFingerprint: fingerprint,
                bestAccess: bestAccess,
                packageKeys: packageKeys,
                observedAt: .now
            ))

            let accessSummary = markets
                .map { "\($0.rawValue)=\(current[$0]?.rawValue ?? "unknown")" }
                .joined(separator: ",")
            Self.longbridgeLogger.notice(
                "Quote access client=\(fingerprint, privacy: .public) packages=\(packageKeys.joined(separator: ","), privacy: .public) access=\(accessSummary, privacy: .public)"
            )
            if !longbridgeDowngradedMarkets.isEmpty {
                let markets = longbridgeDowngradedMarkets.map(\.rawValue).sorted().joined(separator: ",")
                Self.longbridgeLogger.error(
                    "Quote entitlement downgrade client=\(fingerprint, privacy: .public) markets=\(markets, privacy: .public)"
                )
            }
        } catch {
            Self.longbridgeLogger.error(
                "Quote access inspection failed error=\(error.localizedDescription, privacy: .public)"
            )
        }
    }

    private struct LongbridgeAccessSnapshot: Codable {
        var clientFingerprint: String
        var bestAccess: [String: LongbridgeQuoteAccess]
        var packageKeys: [String]
        var observedAt: Date
    }

    private static func loadLongbridgeAccessSnapshot() -> LongbridgeAccessSnapshot? {
        guard let data = UserDefaults.standard.data(forKey: longbridgeAccessSnapshotKey) else {
            return nil
        }
        return try? JSONDecoder().decode(LongbridgeAccessSnapshot.self, from: data)
    }

    private static func saveLongbridgeAccessSnapshot(_ snapshot: LongbridgeAccessSnapshot) {
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        UserDefaults.standard.set(data, forKey: longbridgeAccessSnapshotKey)
    }

    // MARK: - Menu bar text

    var menuBarItem: WatchItem? {
        switch settings.menuBarMode {
        case .compact:
            return nil
        case .single:
            let items = sharedWatchlist.allItems
            guard !items.isEmpty else { return nil }
            if let primary = settings.primarySymbol,
               let item = items.first(where: { $0.symbol == primary }) {
                return item
            }
            return items.first
        case .rotate:
            let items = sharedWatchlist.items(in: menuBarRotationGroupID)
            guard !items.isEmpty else { return nil }
            return items[rotationIndex % items.count]
        }
    }

    var menuBarRotationGroupID: UUID? {
        if let id = settings.rotateGroupID, sharedWatchlist.group(for: id) != nil { return id }
        return sharedWatchlist.groups.first?.id
    }

    /// The markets the menu bar quote speaks for right now: the fixed symbol in
    /// single mode, every market in the rotation group in rotate mode. Compact
    /// mode shows no quote and has nothing to gate.
    private var menuBarSessionMarkets: [Market] {
        switch settings.menuBarMode {
        case .compact: return []
        case .single: return menuBarItem.map { [$0.symbol.market] } ?? []
        case .rotate:
            return Array(Set(sharedWatchlist.items(in: menuBarRotationGroupID).map { $0.symbol.market }))
        }
    }

    /// Whether whatever the menu bar displays sits inside its continuous session
    /// (lunch counts as open). With no market to judge, the quote stays visible.
    var menuBarQuoteInSession: Bool {
        let markets = menuBarSessionMarkets
        guard !markets.isEmpty else { return true }
        return markets.contains { TradingCalendar.isInContinuousSession($0) }
    }

    func setMenuBarRotationGroup(_ id: UUID) {
        guard sharedWatchlist.group(for: id) != nil else { return }
        settings.rotateGroupID = id
        rotationIndex = 0
    }

    @discardableResult
    func selectBrokerageAccount(_ id: BrokerageAccountID) -> Bool {
        guard watchlist.selectBrokerageAccount(id) else { return false }
        // Account changes can also come from the main window while the menu is closed.
        intradayT.resetSelection()
        intradayT.recordedFillNotice = nil
        poolBudgets.selectBrokerageAccount(id)
        sectorLimits.selectBrokerageAccount(id)
        pendingPlanAlertTarget = nil
        pendingPoolPlanID = nil
        pendingJournalTransactionID = nil
        _ = preparePositionAllocations()
        watchlistSymbolsChanged()
        engine.poke()
        return true
    }


    func watchlistGroupsChanged() {
        if settings.rotateGroupID != menuBarRotationGroupID {
            settings.rotateGroupID = menuBarRotationGroupID
        }
        rotationIndex = 0
    }

    var menuBarText: String {
        guard let item = menuBarItem else { return AppBrand.name }
        guard let quote = market.quote(for: item.symbol) else {
            return shortName(for: item)
        }
        return "\(shortName(for: item)) \(PriceFormatter.price(quote.price, market: item.symbol.market)) \(PriceFormatter.percent(quote.changePercent))"
    }

    /// One presentation name per instrument, independent of whichever provider
    /// currently supplies its price. Quote names remain source metadata only.
    func displayName(for symbol: SymbolID) -> String {
        if let item = sharedWatchlist.item(for: symbol) {
            return item.resolvedDisplayName
        }
        if let index = symbol.indexID {
            return index.displayName
        }
        if let board = symbol.sectorIndex {
            return board.displayName
        }
        if let chineseName = KoreanSecurityCatalog.displayName(for: symbol) {
            return chineseName
        }
        return market.quote(for: symbol)?.name ?? symbol.displayCode
    }

    /// Calculated benchmarks, not traded securities: catalog indices carry an
    /// `indexID`; search-classified ones rely on the stored instrument type.
    func isIndex(_ symbol: SymbolID) -> Bool {
        symbol.indexID != nil || symbol.sectorIndex != nil
            || sharedWatchlist.item(for: symbol)?.resolvedInstrumentType == .index
    }

    /// The US pre/post setting only applies to instruments that trade those
    /// sessions. Indices (NASDAQ Composite, S&P 500, …) compute during regular
    /// hours only, so their charts never get extended-hours wings.
    func showsExtendedHours(for symbol: SymbolID) -> Bool {
        settings.showsUSExtendedHours && symbol.market == .us && !isIndex(symbol)
    }

    // Holdings belong to one account. Shared groups may span several ledgers.
    var prefersMenuHoldings = true

    var menuHoldings: [WatchItem] {
        let portfolio = watchlist.brokeragePortfolio(for: watchlist.activeBrokerageAccountID)
        return (portfolio.items + portfolio.retainedHistoryItems).filter(\.hasPosition)
    }

    // A hand-maintained holdings group wins across accounts, including
    // when an old, unassigned portfolio still has nonzero quantities.
    var offersMenuHoldings: Bool {
        !sharedWatchlist.groups.contains {
            let name = $0.name.trimmingCharacters(in: .whitespacesAndNewlines)
            return name == "持仓" || name.caseInsensitiveCompare("Holdings") == .orderedSame
        } && !menuHoldings.isEmpty
    }

    var showsMenuHoldings: Bool { prefersMenuHoldings && offersMenuHoldings }
    var menuQuoteItems: [WatchItem] { showsMenuHoldings ? menuHoldings : sharedWatchlist.items }

    var showsMenuSessionControls: Bool {
        guard showsMenuHoldings else { return showsUSWatchlistSessionControls }
        let symbols = menuHoldings.map(\.symbol)
        return symbols.allSatisfy { $0.market == .us } && symbols.contains { !isIndex($0) }
    }

    var showsUSWatchlistSessionControls: Bool {
        guard let symbols = sharedWatchlist.selectedGroup?.symbols else { return false }
        return symbols.allSatisfy { $0.market == .us } && symbols.contains { !isIndex($0) }
    }

    private func shortName(for item: WatchItem) -> String {
        // US stocks use the ticker (AAPL is shorter than "Apple Inc."); Chinese names are truncated to the first 5 characters
        if item.symbol.market == .us { return item.symbol.code }
        return String(item.resolvedDisplayName.prefix(5))
    }

    // MARK: - Rotation

    /// A half-minute clock the menu bar label reads so the trading-hours gate can
    /// flip the pill at a session boundary even when no quote push arrives. The
    /// label redraws on quote updates anyway; this only covers the quiet edges.
    /// Kept off TimelineView: a scheduler inside the MenuBarExtra label keeps the
    /// status item from ever materializing.
    private(set) var menuBarClock = Date()

    func requestPrivateCloudSync(_ enabled: Bool) {
        if enabled {
            guard !folderSync.isConfigured else {
                cloudSyncConfigurationError = "请先备份并解除文件夹同步；不能让两套同步同时写同一个账本。"; return
            }
            let id = (Bundle.main.object(forInfoDictionaryKey: "FFFCloudKitContainerIdentifier") as? String) ?? ""
            guard !id.isEmpty, !id.hasPrefix("$(") else {
                cloudSyncConfigurationError = "当前本地签名构建未配置已授权的 iCloud 容器；不会因此访问或迁移你的账本。"; return
            }
            guard localBackups.createManualBackup() else {
                cloudSyncConfigurationError = "本机备份未成功，未开启云同步。"; return
            }
        }
        cloudSyncDefaults?.set(enabled, forKey: "pulse.cloudSync.enabled")
        cloudSyncRequested = enabled
        cloudSyncConfigurationError = "选择已保存，重新启动 App 后生效。当前同步方式在重启前保持不变。"
    }

    private func startMenuBarClock() {
        Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                self?.menuBarClock = .now
            }
        }
    }

    private func startRotation() {
        rotationTask = Task { [weak self] in
            while !Task.isCancelled {
                let interval = self?.settings.rotateInterval ?? 6
                try? await Task.sleep(for: .seconds(interval))
                guard let self, self.settings.menuBarMode == .rotate else { continue }
                let count = self.sharedWatchlist.items(in: self.menuBarRotationGroupID).count
                guard count > 0 else { continue }
                self.rotationIndex = (self.rotationIndex + 1) % count
            }
        }
    }

    // MARK: - MCP agent endpoint

    func setMCPEnabled(_ enabled: Bool) {
        settings.mcpEnabled = enabled
        guard let agentServer else { return }
        if enabled {
            agentServer.start()
        } else {
            agentServer.stop()
        }
    }

    // MARK: - Settings wiring

    func pollInterval(for providerID: String) -> TimeInterval {
        engine.pollInterval(for: providerID)
    }

    func setPollInterval(_ interval: TimeInterval, for providerID: String) {
        settings.providerPollIntervals[providerID] = interval
        engine.setPollOverride(interval, for: providerID)
    }

    // MARK: - Live watchlist (push-first home page)

    @ObservationIgnored private var watchlistStreamTask: Task<Void, Never>?
    @ObservationIgnored private var watchlistStreamSessionID: UUID?
    @ObservationIgnored private var visibleHosts: Set<PulseHost> = []
    @ObservationIgnored private var detailInterestedSymbols: Set<SymbolID> = []
    @ObservationIgnored private var pendingPushes: [SymbolID: Quote] = [:]
    @ObservationIgnored private var pushFlushTask: Task<Void, Never>?

    private var isAnyHostVisible: Bool { !visibleHosts.isEmpty }

    /// While the watchlist is on screen, every symbol served by a streaming source ticks
    /// live; the rest keep their source's poll cadence. Nothing on screen unsubscribes —
    /// the menu bar text is fine at poll granularity.
    ///
    /// The panel and the pinned window are independent hosts that can overlap, so the
    /// subscription follows whether *any* of them is showing rather than the last one to
    /// report. Only the transitions matter: a host appearing while another is already
    /// visible must not tear down and rebuild a healthy stream.
    func setHostVisible(_ host: PulseHost, _ visible: Bool) {
        let wasVisible = isAnyHostVisible
        if visible {
            visibleHosts.insert(host)
        } else {
            visibleHosts.remove(host)
        }
        guard wasVisible != isAnyHostVisible else { return }

        // The reorder UI cannot outlive its host; if it was active on close,
        // release the quote hold so the menu bar keeps updating.
        if !isAnyHostVisible { setUserReordering(false) }
        restartWatchlistStream()
    }

    /// Re-subscribes after watchlist edits while the watchlist is on screen.
    func watchlistSymbolsChanged() {
        guard isAnyHostVisible || !detailInterestedSymbols.isEmpty else { return }
        restartWatchlistStream()
    }

    /// True while a configured live source is being connected or actively delivering.
    /// Deliberate popover lifecycle cancellations keep this stable to avoid status flicker;
    /// unsupported configuration and unexpected stream termination reset it.
    private(set) var liveStreaming = false

    private func restartWatchlistStream() {
        watchlistStreamTask?.cancel()
        watchlistStreamTask = nil
        watchlistStreamSessionID = nil
        let symbols = Set(isAnyHostVisible ? watchlist.quoteSymbols : [])
            .union(detailInterestedSymbols)
            .sorted { $0.displayCode < $1.displayCode }
        guard !symbols.isEmpty else {
            liveStreaming = false
            return
        }
        guard hasEnabledStreamingProvider(for: symbols),
              let stream = provider.quoteStream(for: symbols) else {
            liveStreaming = false
            return
        }
        liveStreaming = true
        let sessionID = UUID()
        watchlistStreamSessionID = sessionID
        watchlistStreamTask = Task { [weak self] in
            do {
                for try await quote in stream {
                    guard self?.watchlistStreamSessionID == sessionID else { return }
                    self?.liveStreaming = true
                    self?.ingestStreamedQuote(quote)
                }
            } catch {
                // Stream dropped (socket reconnect etc.); polling still covers the list.
            }
            guard let self, self.watchlistStreamSessionID == sessionID else { return }
            self.watchlistStreamTask = nil
            self.watchlistStreamSessionID = nil
            if !Task.isCancelled {
                self.liveStreaming = false
            }
        }
    }

    private func hasEnabledStreamingProvider(for symbols: [SymbolID]) -> Bool {
        providerDescriptors.contains { descriptor in
            descriptor.capabilities.contains(.streaming)
                && isProviderEnabled(descriptor.id)
                && (descriptor.id != LongbridgeProvider.providerID || longbridgeConfigured)
                && symbols.contains { descriptor.supports(.streaming, in: $0.market) }
        }
    }

    /// Pushes arrive per tick and per symbol; flushing them through a short buffer keeps a
    /// busy market from re-rendering the list dozens of times per second. Detail-page
    /// streams feed the same buffer so every push path shares the coalescing and gating.
    func ingestStreamedQuote(_ quote: Quote) {
        pendingPushes[quote.symbol] = quote
        guard pushFlushTask == nil else { return }
        pushFlushTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard let self else { return }
            self.pushFlushTask = nil
            self.flushPendingPushes()
        }
    }

    /// An open NSMenu (sort submenu, poll-interval picker, row context menu…) cannot survive
    /// its host view being re-rendered every 250ms, so store writes hold while any menu
    /// tracks; the buffer keeps absorbing ticks and flushes the moment tracking ends.
    private func flushPendingPushes() {
        guard menuTrackingDepth == 0, !isUserReordering, !pendingPushes.isEmpty else { return }
        let batch = Array(pendingPushes.values)
        pendingPushes = [:]
        applyQuoteNameUpgrades(batch)
        market.applyStreamed(batch)
    }

    private func applyQuoteNameUpgrades(_ quotes: [Quote]) {
        for quote in quotes {
            guard let name = quote.name,
                  let providerID = quote.sourceID,
                  let source = provider.displayNameSource(
                    for: providerID,
                    market: quote.symbol.market,
                    name: name
                  ) else {
                continue
            }
            watchlist.upgradeDisplayName(
                for: quote.symbol,
                to: name,
                source: source
            )
        }
    }

    @ObservationIgnored private var menuTrackingDepth = 0
    @ObservationIgnored private var isUserReordering = false

    /// Drag-to-reorder shares the NSMenu constraint: the AppKit drag session (and its
    /// drop indicator) dies the moment the host rows re-render under it. While the
    /// reorder UI is active every quote path holds — pushes keep buffering above, the
    /// polling engine skips applying — and both catch up the moment the mode ends.
    func setUserReordering(_ active: Bool) {
        guard isUserReordering != active else { return }
        isUserReordering = active
        engine.writesHeld = active
        if !active { flushPendingPushes() }
    }

    private func observeMenuTracking() {
        NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.menuTrackingDepth += 1 }
        }
        NotificationCenter.default.addObserver(forName: NSMenu.didEndTrackingNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.menuTrackingDepth = max(0, self.menuTrackingDepth - 1)
                self.flushPendingPushes()
            }
        }
    }

    /// Minimum quote delay (in seconds) for a market: fallback only when the active quote source is unknown.
    func quoteDelay(for market: Market) -> TimeInterval {
        let delays = provider.registeredDescriptors
            .filter { !settings.disabledProviderIDs.contains($0.id) && $0.supports(.quotes, in: market) }
            .compactMap { $0.delay[market] }
        return delays.min() ?? 0
    }

    func quoteDelay(for quote: Quote) -> TimeInterval {
        quote.sourceDelay ?? quoteDelay(for: quote.symbol.market)
    }

    func quoteTimingText(for quote: Quote) -> String {
        var parts = [PulseLocalization.localizedString(
            "quote.timing.market",
            quoteMarketTimeText(for: quote)
        )]
        if let sourceName = quote.sourceName {
            parts.append(sourceName)
        }
        let delay = quoteDelay(for: quote)
        if delay > 0 {
            parts.append(PulseLocalization.localizedString("quote.delay.minutes", Int(delay / 60)))
        }
        return parts.joined(separator: " · ")
    }

    func quoteMarketTimeText(for quote: Quote) -> String {
        let market = quote.symbol.market
        return "\(formatMarketTime(quote.timestamp, market: market)) \(market.timeZoneDisplayName)"
    }

    func quoteDelayText(for quote: Quote) -> String? {
        let delay = quoteDelay(for: quote)
        guard delay > 0 else { return nil }
        return PulseLocalization.localizedString("quote.delay.minutes", Int(delay / 60))
    }

    /// How often a realtime price actually refreshes, for sources Pulse polls.
    /// Nil for pushing sources — there "realtime" already says it — and nil when
    /// the source is delayed, since that number is the one that matters then.
    func quoteCadenceText(for quote: Quote) -> String? {
        guard quoteDelay(for: quote) == 0,
              let sourceID = quote.sourceID,
              let descriptor = providerDescriptors.first(where: { $0.id == sourceID }),
              let seconds = descriptor.pollingCadenceSeconds(interval: pollInterval(for: sourceID))
        else { return nil }
        return PulseLocalization.localizedString("quote.cadence.seconds", seconds)
    }

    private func formatMarketTime(_ date: Date, market: Market) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        formatter.timeZone = market.timeZone
        return formatter.string(from: date)
    }

    // MARK: - Search

    /// Errors are surfaced by the UI (to distinguish "no results" from "provider error")
    func search(_ query: String) async throws -> [SymbolInfo] {
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else { return [] }
        #if DEBUG
        if isOfflinePreview { return MainWindowDemo.search(query) }
        #endif
        var results = try await provider.search(query)
        guard !results.isEmpty,
              let preferredNames = try? await provider.preferredSecurityNames(
                for: results.map(\.symbol)
              ) else {
            return results
        }
        let namesBySymbol = Dictionary(
            uniqueKeysWithValues: preferredNames.map { ($0.symbol, $0) }
        )
        for index in results.indices {
            guard let preferred = namesBySymbol[results[index].symbol] else { continue }
            let current = results[index].displayNameSource
            // A search result is not a persisted watermark, so an equally-ranked
            // offer from the same language still refreshes it.
            if preferred.source.outranks(current)
                || (preferred.source.priority == current?.priority
                    && preferred.source.localeIdentifier == current?.localeIdentifier) {
                results[index].name = preferred.name
                results[index].displayNameSource = preferred.source
            }
        }
        return results
    }
}

extension AppState: AgentSymbolSearching {}

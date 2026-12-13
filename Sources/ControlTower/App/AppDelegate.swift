import AppKit
import ControlTowerCore
import Logging
import UserNotifications

#if ENABLE_SPARKLE
import Sparkle
#endif

/// Application delegate handling lifecycle, menu bar, and notifications.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    // MARK: - Stores

    let settingsStore: SettingsStore
    let usageStore: UsageStore
    let accountStore: AccountStore
    let notificationStore: NotificationHistoryStore
    let ledgerStore: TokenLedgerStore

    // MARK: - Controllers

    private var statusItemController: StatusItemController?
    private var database: UsageDatabase?
    private var transcriptWatcher: TranscriptWatcher?

    #if ENABLE_SPARKLE
    private var updaterController: SPUStandardUpdaterController?
    #endif

    // MARK: - Logging

    private let logger = Logger(label: "com.controltower.app")

    // MARK: - Initialization

    override init() {
        self.settingsStore = SettingsStore()
        self.usageStore = UsageStore()
        self.accountStore = AccountStore()
        self.notificationStore = NotificationHistoryStore()
        self.ledgerStore = TokenLedgerStore()

        super.init()

        let settings = self.settingsStore
        self.usageStore.enabledProviders = { settings.enabledProviders }
        self.usageStore.refreshInterval = { settings.refreshInterval }
        self.usageStore.alertSettings = {
            var thresholds: Set<Int> = []
            if settings.notifyAt80 { thresholds.insert(80) }
            if settings.notifyAt90 { thresholds.insert(90) }
            if settings.notifyAt95 { thresholds.insert(95) }
            return UsageAlertSettings(
                warningThresholds: thresholds,
                depleted: settings.notifyDepleted,
                restored: settings.notifyRestored
            )
        }
    }

    // MARK: - Application Lifecycle

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Configure as menu bar only app (no dock icon)
        NSApp.setActivationPolicy(.accessory)
        NSApp.mainMenu = Self.makeMainMenu()

        // A menu bar app has no visible windows, which is exactly when macOS
        // would otherwise quit it on its own.
        ProcessInfo.processInfo.disableAutomaticTermination("Menu bar app stays running")
        ProcessInfo.processInfo.disableSuddenTermination()

        self.logger.info("Control Tower launching...")
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Initialize database
        do {
            let database = try UsageDatabase.open()
            self.database = database
            self.usageStore.setDatabase(database)
            self.logger.info("Database initialized")
            // Keep six months of usage history.
            Task.detached {
                _ = try? await database.pruneUsageRecords(olderThan: Date().addingTimeInterval(-180 * 86_400))
            }
        } catch {
            self.logger.error("Failed to initialize database: \(error)")
        }

        // Use real provider data
        self.usageStore.useMockData = false

        // Usage alerts; clicking one opens the popover.
        UsageNotifier.shared.start()
        UsageNotifier.shared.onOpen = { [weak self] in
            self?.statusItemController?.openPopover()
        }

        // Setup Sparkle updater
        // Sparkle needs an appcast URL and signing key in Info.plist; without
        // them it shows an error alert at every launch.
        #if ENABLE_SPARKLE
        let info = Bundle.main.infoDictionary ?? [:]
        if let feed = info["SUFeedURL"] as? String, info["SUPublicEDKey"] != nil {
            let controller = SPUStandardUpdaterController(
                startingUpdater: true,
                updaterDelegate: nil,
                userDriverDelegate: nil
            )
            self.updaterController = controller
            self.logger.info("Sparkle started (feed \(feed), automatic checks \(controller.updater.automaticallyChecksForUpdates))")
        } else {
            self.logger.warning("Sparkle not started: Info.plist lacks SUFeedURL or SUPublicEDKey, so this copy cannot update itself")
        }
        #endif

        // Create status bar controller
        self.statusItemController = StatusItemController(
            settingsStore: self.settingsStore,
            usageStore: self.usageStore,
            accountStore: self.accountStore,
            ledgerStore: self.ledgerStore
        )

        // Start initial refresh
        Task {
            await self.usageStore.refresh()
        }

        // Warm up the token ledger in the background so the popover opens
        // with data (the first run indexes transcript history; afterwards
        // scans are incremental).
        self.ledgerStore.refresh()

        // Include both providers so desktop and CLI usage updates live.
        let watchPaths = (TokenLedger.watchRoots() + CodexLedger.watchRoots()).map(\.path)
        self.transcriptWatcher = TranscriptWatcher(paths: watchPaths) { [weak self] in
            Task { @MainActor [weak self] in
                self?.ledgerStore.refresh(force: true)
            }
        }

        // Setup refresh timer
        self.setupRefreshTimer()
        self.observeRefreshIntervalChanges()

        self.logger.info("Control Tower ready")
    }

    func applicationWillTerminate(_ notification: Notification) {
        self.logger.info("Control Tower terminating...")
    }

    /// A menu bar app keeps running when its last window closes: closing
    /// Settings hides it, like Telegram, and only Quit stops the app.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// Don't reopen windows that were open at the last quit; otherwise Settings
    /// pops up by itself at every launch.
    func application(_ app: NSApplication, shouldSaveSecureApplicationState coder: NSCoder) -> Bool {
        false
    }

    func application(_ app: NSApplication, shouldRestoreSecureApplicationState coder: NSCoder) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // Show menu when clicking dock icon (if visible)
        self.statusItemController?.showMenu()
        return false
    }

    /// The menu bar is hidden for this app, but its key equivalents still
    /// work: Cmd+C/V/X/A/Z in text fields, Cmd+W to close Settings, Cmd+Q.
    private static func makeMainMenu() -> NSMenu {
        let main = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit Control Tower", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        let fileItem = NSMenuItem()
        let fileMenu = NSMenu(title: "File")
        fileMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileItem.submenu = fileMenu
        main.addItem(fileItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        main.addItem(editItem)

        return main
    }

    // MARK: - Notifications

    /// Sends the weekly summary once a week, from Monday 9:00 on.
    private func sendWeeklySummaryIfDue(now: Date = Date()) {
        guard self.settingsStore.notifyWeeklySummary,
              let combined = self.ledgerStore.combinedSnapshot else { return }
        let defaults = UserDefaults.standard
        guard let week = WeeklySummarySchedule.dueWeek(
            now: now,
            lastSentWeek: defaults.string(forKey: SettingsStore.weeklySummaryWeekKey)
        ) else { return }
        defaults.set(week, forKey: SettingsStore.weeklySummaryWeekKey)

        let window = combined.window(.week)
        guard window.totals.totalTokens > 0 else { return }
        UsageNotifier.shared.post(
            id: "weekly-summary",
            title: "Your AI usage, last 7 days",
            body: WeeklySummarySchedule.body(totals: window.totals, byProvider: window.byProvider)
        )
    }

    // MARK: - Refresh Timer

    private var refreshTimer: Timer?

    private func setupRefreshTimer() {
        // Cancel existing timer
        self.refreshTimer?.invalidate()

        // Create new timer based on settings
        let interval = self.settingsStore.refreshInterval
        self.refreshTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.usageStore.refresh()
                self?.ledgerStore.refresh()
                self?.sendWeeklySummaryIfDue()
            }
        }

        self.logger.info("Refresh timer set to \(Int(interval))s")
    }

    /// Rebuilds the refresh timer whenever the interval setting changes.
    private func observeRefreshIntervalChanges() {
        withObservationTracking {
            _ = self.settingsStore.refreshInterval
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.setupRefreshTimer()
                self.observeRefreshIntervalChanges()
            }
        }
    }

    // MARK: - Actions

    func openSettings() {
        SettingsWindowController.shared.show(settings: self.settingsStore, usageStore: self.usageStore)
    }

    func refreshNow() {
        Task {
            await self.usageStore.refresh(userInitiated: true)
        }
    }

    func quit() {
        NSApp.terminate(nil)
    }
}

// MARK: - Settings Store (Observable)

@MainActor
@Observable
final class SettingsStore {
    // Every setting is saved as soon as it changes; previously only the
    // provider toggles saved, so other changes were lost on relaunch.
    // General
    var refreshInterval: TimeInterval = 300 { didSet { self.persist() } }
    var launchAtLogin: Bool = false {
        didSet {
            self.persist()
            if !self.isLoading { LaunchAtLogin.apply(self.launchAtLogin) }
        }
    }

    // Providers
    var enabledProviders: Set<ProviderID> = Set(ProviderID.allCases) { didSet { self.persist() } }

    // Notifications
    var notifyAt80: Bool = true { didSet { self.persist() } }
    var notifyAt90: Bool = true { didSet { self.persist() } }
    var notifyAt95: Bool = true { didSet { self.persist() } }
    var notifyDepleted: Bool = true { didSet { self.persist() } }
    var notifyRestored: Bool = true { didSet { self.persist() } }
    var notifyWeeklySummary: Bool = false {
        didSet {
            self.persist()
            // Turning it on starts with next week's summary, not one right away.
            if !self.isLoading, self.notifyWeeklySummary, !oldValue {
                UserDefaults.standard.set(
                    WeeklySummarySchedule.weekKey(for: Date()),
                    forKey: Self.weeklySummaryWeekKey
                )
            }
        }
    }

    /// The ISO week of the last weekly summary sent.
    static let weeklySummaryWeekKey = "weeklySummaryLastWeek"

    // Advanced
    var debugMode: Bool = false { didSet { self.persist() } }

    @ObservationIgnored private var isLoading = false

    init() {
        self.isLoading = true
        self.loadFromDefaults()
        self.isLoading = false
        // Keep the switch in step with what macOS actually has registered.
        self.isLoading = true
        self.launchAtLogin = LaunchAtLogin.isEnabled
        self.isLoading = false
    }

    private func persist() {
        guard !self.isLoading else { return }
        self.saveToDefaults()
    }

    private func loadFromDefaults() {
        let defaults = UserDefaults.standard

        self.refreshInterval = defaults.double(forKey: "refreshInterval")
        if self.refreshInterval == 0 {
            self.refreshInterval = 300
        }

        self.launchAtLogin = defaults.bool(forKey: "launchAtLogin")

        if let providers = defaults.array(forKey: "enabledProviders") as? [String] {
            self.enabledProviders = Set(providers.compactMap { ProviderID(rawValue: $0) })
        }

        self.notifyAt80 = defaults.object(forKey: "notifyAt80") as? Bool ?? true
        self.notifyAt90 = defaults.object(forKey: "notifyAt90") as? Bool ?? true
        self.notifyAt95 = defaults.object(forKey: "notifyAt95") as? Bool ?? true
        self.notifyDepleted = defaults.object(forKey: "notifyDepleted") as? Bool ?? true
        self.notifyRestored = defaults.object(forKey: "notifyRestored") as? Bool ?? true
        self.notifyWeeklySummary = defaults.bool(forKey: "notifyWeeklySummary")
        self.debugMode = defaults.bool(forKey: "debugMode")
    }

    func saveToDefaults() {
        let defaults = UserDefaults.standard

        defaults.set(self.refreshInterval, forKey: "refreshInterval")
        defaults.set(self.launchAtLogin, forKey: "launchAtLogin")
        defaults.set(self.enabledProviders.map(\.rawValue), forKey: "enabledProviders")
        defaults.set(self.notifyAt80, forKey: "notifyAt80")
        defaults.set(self.notifyAt90, forKey: "notifyAt90")
        defaults.set(self.notifyAt95, forKey: "notifyAt95")
        defaults.set(self.notifyDepleted, forKey: "notifyDepleted")
        defaults.set(self.notifyRestored, forKey: "notifyRestored")
        defaults.set(self.notifyWeeklySummary, forKey: "notifyWeeklySummary")
        defaults.set(self.debugMode, forKey: "debugMode")
    }
}

// MARK: - Usage Store (Observable)

@MainActor
@Observable
final class UsageStore {
    var snapshots: [ProviderID: UsageSnapshot] = [:]
    var errors: [ProviderID: String] = [:]
    var lastRefresh: Date?
    var isRefreshing: Bool = false
    var useMockData: Bool = false // Set to true to use mock data

    /// Peak of each limit per reset window, so a limit that just reset can
    /// still show how much of the previous window was used. Saved across launches.
    private(set) var windowPeaks: WindowPeakTracker = UsageStore.loadWindowPeaks()

    /// The refresh interval, to judge when a reading is out of date.
    @ObservationIgnored var refreshInterval: @MainActor () -> TimeInterval = { 300 }

    /// Whether a provider's last reading is current. Nil when there is none.
    func freshness(for provider: ProviderID, now: Date = Date()) -> UsageFreshness? {
        guard let snapshot = self.snapshots[provider] else { return nil }
        return snapshot.freshness(
            now: now,
            refreshError: self.errors[provider],
            staleAfter: UsageFreshness.staleAfter(refreshInterval: self.refreshInterval())
        )
    }

    /// Which alerts to send; set by AppDelegate from the settings.
    @ObservationIgnored var alertSettings: @MainActor () -> UsageAlertSettings = { UsageAlertSettings() }
    @ObservationIgnored private var alertTracker: UsageAlertTracker = UsageStore.loadAlertTracker()

    /// Which providers to fetch; set by AppDelegate from the settings.
    @ObservationIgnored var enabledProviders: @MainActor () -> Set<ProviderID> = { Set(ProviderID.allCases) }

    private var database: UsageDatabase?
    @ObservationIgnored private var pendingUserRefresh = false
    private static let logger = Logger(label: "com.controltower.usage")

    private static let windowPeaksKey = "windowPeaks"
    private static let alertTrackerKey = "usageAlerts"

    private static func loadAlertTracker() -> UsageAlertTracker {
        guard let data = UserDefaults.standard.data(forKey: alertTrackerKey),
              let tracker = try? JSONDecoder().decode(UsageAlertTracker.self, from: data) else {
            return UsageAlertTracker()
        }
        return tracker
    }

    private func saveAlertTracker() {
        if let data = try? JSONEncoder().encode(self.alertTracker) {
            UserDefaults.standard.set(data, forKey: Self.alertTrackerKey)
        }
    }

    private static func loadWindowPeaks() -> WindowPeakTracker {
        guard let data = UserDefaults.standard.data(forKey: windowPeaksKey),
              let tracker = try? JSONDecoder().decode(WindowPeakTracker.self, from: data) else {
            return WindowPeakTracker()
        }
        return tracker
    }

    private func saveWindowPeaks() {
        if let data = try? JSONEncoder().encode(self.windowPeaks) {
            UserDefaults.standard.set(data, forKey: Self.windowPeaksKey)
        }
    }

    func setDatabase(_ db: UsageDatabase) {
        self.database = db
    }

    /// - Parameter userInitiated: true when the user clicked Refresh. Only then
    ///   may macOS show a keychain dialog; timer refreshes stay silent.
    func refresh(userInitiated: Bool = false) async {
        guard !self.isRefreshing else {
            // A click during a background refresh must still run: it is the
            // only refresh allowed to ask for keychain access.
            if userInitiated { self.pendingUserRefresh = true }
            return
        }
        self.isRefreshing = true

        if useMockData {
            // Generate mock data for testing
            for provider in ProviderID.allCases {
                self.snapshots[provider] = UsageSnapshot(
                    providerID: provider,
                    primary: RateWindow(
                        usedPercent: Double.random(in: 10...90),
                        usedTokens: Int.random(in: 1000...50000),
                        limitTokens: 100000,
                        windowMinutes: 300,
                        resetsAt: Date().addingTimeInterval(3600),
                        label: "Session"
                    ),
                    secondary: RateWindow(
                        usedPercent: Double.random(in: 5...50),
                        usedTokens: Int.random(in: 10000...200000),
                        limitTokens: 500000,
                        windowMinutes: 10080,
                        resetsAt: Date().addingTimeInterval(86400 * 3),
                        label: "Weekly"
                    ),
                    updatedAt: Date()
                )
                self.errors.removeValue(forKey: provider)
            }
        } else {
            // Fetch only the providers the user enabled: a disabled provider
            // must not read credentials (or trigger keychain dialogs).
            let enabled = self.enabledProviders()
            let providers = ProviderID.allCases.filter { enabled.contains($0) }
            for provider in ProviderID.allCases where !enabled.contains(provider) {
                self.errors.removeValue(forKey: provider)
            }
            let context = ProviderService.defaultAppContext(allowsInteraction: userInitiated)
            let started = Date()
            let results = await ProviderService.shared.fetchAll(providers: providers, context: context)
            var alerts: [UsageAlert] = []
            var anySucceeded = false
            Self.logger.info("Refreshed \(providers.count) providers in \(String(format: "%.1f", Date().timeIntervalSince(started)))s (user: \(userInitiated))")

            for (provider, outcome) in results {
                switch outcome.result {
                case .success(let result):
                    Self.logger.info("\(provider.rawValue): ok via \(result.sourceLabel)")
                    self.snapshots[provider] = result.usage
                    self.windowPeaks.observe(result.usage)
                    alerts += self.alertTracker.evaluate(result.usage, settings: self.alertSettings())
                    anySucceeded = true
                    self.errors.removeValue(forKey: provider)

                    // Record to database for analytics
                    if let db = database {
                        try? await db.recordUsage(result.usage)
                    }

                case .failure(let error):
                    Self.logger.notice("\(provider.rawValue): \(error.localizedDescription)")
                    self.errors[provider] = error.localizedDescription
                    // Keep old snapshot if available
                }
            }
            UsageNotifier.shared.deliver(alerts)
            // "Updated ..." must not move when every provider failed.
            if anySucceeded {
                self.lastRefresh = Date()
            }
        }

        self.saveWindowPeaks()
        self.saveAlertTracker()
        if self.useMockData {
            self.lastRefresh = Date()
        }
        self.isRefreshing = false

        if self.pendingUserRefresh {
            self.pendingUserRefresh = false
            await self.refresh(userInitiated: true)
        }
    }

    func refresh(provider: ProviderID) async {
        // Called from the provider's Refresh button in Settings.
        let context = ProviderService.defaultAppContext(allowsInteraction: true)
        let outcome = await ProviderService.shared.fetch(provider: provider, context: context)

        switch outcome.result {
        case .success(let result):
            self.snapshots[provider] = result.usage
            self.windowPeaks.observe(result.usage)
            self.saveWindowPeaks()
            UsageNotifier.shared.deliver(self.alertTracker.evaluate(result.usage, settings: self.alertSettings()))
            self.saveAlertTracker()
            self.errors.removeValue(forKey: provider)

            if let db = database {
                try? await db.recordUsage(result.usage)
            }

        case .failure(let error):
            self.errors[provider] = error.localizedDescription
        }
    }
}

// MARK: - Account Store (Observable)

@MainActor
@Observable
final class AccountStore {
    var accounts: [ProviderID: [ProviderAccount]] = [:]
    var activeAccounts: [ProviderID: UUID] = [:]

    func accounts(for provider: ProviderID) -> [ProviderAccount] {
        self.accounts[provider] ?? []
    }

    func activeAccount(for provider: ProviderID) -> ProviderAccount? {
        guard let activeID = activeAccounts[provider] else { return nil }
        return accounts[provider]?.first { $0.id == activeID }
    }
}

// MARK: - Notification History Store (Observable)

@MainActor
@Observable
final class NotificationHistoryStore {
    var history: [NotificationRecord] = []

    func add(_ record: NotificationRecord) {
        self.history.insert(record, at: 0)
        if self.history.count > 100 {
            self.history = Array(self.history.prefix(100))
        }
    }
}

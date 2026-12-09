import AppKit
import ControlTowerCore
import SwiftUI

/// Controller for the menu bar status item.
@MainActor
final class StatusItemController: NSObject {
    // MARK: - Properties

    private let statusItem: NSStatusItem
    private let settingsStore: SettingsStore
    private let usageStore: UsageStore
    private let accountStore: AccountStore
    private let ledgerStore: TokenLedgerStore

    private var popover: NSPopover?
    private var tooltipTimer: Timer?
    private var cachedCustomIcon: NSImage?
    private var didLoadCustomIcon = false

    // MARK: - Initialization

    init(
        settingsStore: SettingsStore,
        usageStore: UsageStore,
        accountStore: AccountStore,
        ledgerStore: TokenLedgerStore
    ) {
        self.settingsStore = settingsStore
        self.usageStore = usageStore
        self.accountStore = accountStore
        self.ledgerStore = ledgerStore

        // Create status item
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        super.init()

        self.setupStatusItem()
        self.setupObservation()
    }

    isolated deinit {
        self.tooltipTimer?.invalidate()
    }

    // MARK: - Setup

    private func setupStatusItem() {
        guard let button = statusItem.button else { return }

        // Set initial icon
        self.updateIcon()

        // Setup click action
        button.action = #selector(self.statusItemClicked)
        button.target = self
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
    }

    private func setupObservation() {
        // Update the icon when usage data changes (re-arming observation each time).
        self.observeUsageChanges()

        // Low-frequency tick keeps the relative "Updated Xm ago" tooltip fresh.
        self.tooltipTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.updateIcon()
            }
        }
    }

    private func observeUsageChanges() {
        withObservationTracking {
            _ = self.usageStore.snapshots
            _ = self.usageStore.errors
            _ = self.settingsStore.enabledProviders
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.updateIcon()
                self.observeUsageChanges()
            }
        }
    }

    // MARK: - Icon

    private func updateIcon() {
        guard let button = statusItem.button else { return }

        // Get highest usage across enabled providers
        var highestUsage: Double = 0
        for provider in settingsStore.enabledProviders {
            if let snapshot = usageStore.snapshots[provider] {
                highestUsage = max(highestUsage, snapshot.currentHighestUsagePercent() ?? 0)
            }
        }

        // Try to use custom menu bar icon first, fall back to SF Symbols
        if let customIcon = self.loadMenuBarIcon() {
            // Apply tint based on usage level
            if highestUsage >= 90 {
                button.image = self.tintedImage(customIcon, color: .systemRed)
            } else if highestUsage >= 80 {
                button.image = self.tintedImage(customIcon, color: .systemOrange)
            } else {
                button.image = customIcon
                button.image?.isTemplate = true
            }
        } else {
            // Fallback to SF Symbols - use lighthouse/tower-like icons
            let symbolName: String
            if highestUsage >= 90 {
                symbolName = "building.2.fill"
            } else if highestUsage >= 70 {
                symbolName = "building.2.crop.circle.fill"
            } else {
                symbolName = "building.2"
            }

            let config = NSImage.SymbolConfiguration(pointSize: 16, weight: .medium)
            button.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "Control Tower")?
                .withSymbolConfiguration(config)
            button.image?.isTemplate = true
        }

        // Update tooltip
        let tooltip = self.buildTooltip()
        button.toolTip = tooltip
    }

    private func loadMenuBarIcon() -> NSImage? {
        // Load the custom icon once; updateIcon runs frequently and must not hit disk.
        if self.didLoadCustomIcon {
            return self.cachedCustomIcon
        }
        self.didLoadCustomIcon = true

        if let url = Bundle.moduleResources.url(forResource: "menubar-icon", withExtension: "png"),
           let image = NSImage(contentsOf: url) {
            self.cachedCustomIcon = image
        } else if let url = Bundle.main.url(forResource: "menubar-icon", withExtension: "png"),
                  let image = NSImage(contentsOf: url) {
            self.cachedCustomIcon = image
        }
        return self.cachedCustomIcon
    }

    private func tintedImage(_ image: NSImage, color: NSColor) -> NSImage {
        let tinted = image.copy() as! NSImage
        tinted.lockFocus()
        color.set()
        let rect = NSRect(origin: .zero, size: tinted.size)
        rect.fill(using: .sourceAtop)
        tinted.unlockFocus()
        tinted.isTemplate = false
        return tinted
    }

    private func buildTooltip() -> String {
        var lines: [String] = ["Control Tower"]

        for provider in settingsStore.enabledProviders.sorted(by: { $0.rawValue < $1.rawValue }) {
            if let snapshot = usageStore.snapshots[provider], snapshot.hasUsageWindows {
                let usage = snapshot.currentHighestUsagePercent().map { "\(Int($0))%" } ?? "reset"
                let stale = usageStore.freshness(for: provider)?.isLive == false
                    ? " (out of date, \(UsageAge.describe(snapshot.updatedAt)))" : ""
                lines.append("\(provider.displayName): \(usage)\(stale)")
            } else if usageStore.snapshots[provider] != nil {
                lines.append("\(provider.displayName): No limits reported")
            } else if usageStore.errors[provider] != nil {
                lines.append("\(provider.displayName): Error")
            }
        }

        if let lastRefresh = usageStore.lastRefresh {
            let formatter = RelativeDateTimeFormatter()
            formatter.unitsStyle = .abbreviated
            let relative = formatter.localizedString(for: lastRefresh, relativeTo: Date())
            lines.append("Updated \(relative)")
        }

        return lines.joined(separator: "\n")
    }

    // MARK: - Actions

    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent!

        if event.type == .rightMouseUp {
            // Right click - show context menu
            self.showContextMenu()
        } else {
            // Left click - toggle popover
            self.togglePopover()
        }
    }

    func showMenu() {
        self.togglePopover()
    }

    /// Shows the popover if it is not already open (used by notification clicks).
    func openPopover() {
        if let popover, popover.isShown { return }
        self.showPopover()
    }

    private func togglePopover() {
        if let popover, popover.isShown {
            popover.close()
        } else {
            self.showPopover()
        }
    }

    private func showPopover() {
        guard let button = statusItem.button else { return }
        InstalledUpdateMonitor.shared.check()

        // Reuse the popover; data flows from the observable stores, so the
        // content stays current without rebuilding the view hierarchy.
        let popover: NSPopover
        if let existing = self.popover {
            popover = existing
        } else {
            popover = NSPopover()
            // Stay open while the user explores (heatmap, day drill-downs);
            // dismissed by clicking the status item again, pressing Esc, or
            // the explicit close paths below — never by clicking elsewhere.
            popover.behavior = .applicationDefined
            popover.animates = true
            popover.delegate = self

            let contentView = PremiumDashboardView(
                usageStore: self.usageStore,
                settingsStore: self.settingsStore,
                ledgerStore: self.ledgerStore,
                onRefresh: { [weak self] in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.ledgerStore.refresh(force: true)
                        await self.usageStore.refresh(userInitiated: true)
                    }
                },
                onSettings: { [weak self] in
                    self?.popover?.close()
                    self?.openSettings()
                },
                onQuit: { [weak self] in
                    self?.popover?.close()
                    NSApp.terminate(nil)
                },
                onClose: { [weak self] in
                    self?.popover?.close()
                }
            )

            let hostingController = NSHostingController(rootView: contentView)
            // Let SwiftUI determine the size
            hostingController.sizingOptions = [.preferredContentSize]
            popover.contentViewController = hostingController
            self.popover = popover
        }

        // Refresh token data when opening (incremental; typically a few ms).
        self.ledgerStore.refresh()

        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }

    private func showContextMenu() {
        let menu = NSMenu()

        // Refresh
        let refreshItem = NSMenuItem(title: "Refresh Now", action: #selector(self.refreshNow), keyEquivalent: "r")
        refreshItem.target = self
        menu.addItem(refreshItem)

        menu.addItem(.separator())

        // Provider status
        for provider in settingsStore.enabledProviders.sorted(by: { $0.rawValue < $1.rawValue }) {
            let item = NSMenuItem()
            if let snapshot = usageStore.snapshots[provider], snapshot.hasUsageWindows {
                let usage = Int(snapshot.highestUsagePercent)
                item.title = "\(provider.displayName): \(usage)%"
            } else {
                item.title = "\(provider.displayName): --"
            }
            item.isEnabled = false
            menu.addItem(item)
        }

        menu.addItem(.separator())

        // Settings
        let settingsItem = NSMenuItem(title: "Settings...", action: #selector(self.openSettingsAction), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        menu.addItem(.separator())

        // Quit
        let quitItem = NSMenuItem(title: "Quit Control Tower", action: #selector(self.quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        // Show menu
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    // MARK: - Menu Actions

    @objc private func refreshNow() {
        Task {
            await self.usageStore.refresh(userInitiated: true)
        }
    }

    @objc private func openSettingsAction() {
        self.openSettings()
    }

    private func openSettings() {
        SettingsWindowController.shared.show(settings: self.settingsStore, usageStore: self.usageStore)
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}

// MARK: - NSPopoverDelegate

extension StatusItemController: NSPopoverDelegate {}

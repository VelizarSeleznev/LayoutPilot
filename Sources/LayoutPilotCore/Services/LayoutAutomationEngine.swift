import AppKit
import Foundation
import Observation

@MainActor
@Observable
public final class LayoutAutomationEngine {
    public private(set) var snapshot = AutomationSnapshot()
    public private(set) var recentApplications: [RecentApplicationContext] = []
    public private(set) var lastExternalApplication: RecentApplicationContext?
    public private(set) var isRunning = false
    public private(set) var lastErrorMessage: String?
    public private(set) var activeWebsiteDomain: String?
    /// Called after the engine selects an input source. macOS does not tell the selecting
    /// process about its own switch, so listeners that cache the layout need this.
    @ObservationIgnored public var onInputSourceActivated: ((String) -> Void)?

    nonisolated public static let layoutPilotBundleID = "com.velizard.LayoutPilot"
    nonisolated static let recentApplicationLimit = 4

    private let store: LayoutPilotStore
    private let inputSourceClient: InputSourceClient
    private let activeContextProvider: () -> RecentApplicationContext
    private let layoutMemory: LayoutMemory?
    private var workspaceNotificationTokens: [NSObjectProtocol] = []
    private var defaultNotificationTokens: [NSObjectProtocol] = []
    private var websiteRefreshTimer: DispatchSourceTimer?
    private let websiteLookupQueue = DispatchQueue(
        label: "com.velizard.LayoutPilot.website-lookup",
        qos: .utility
    )
    private var websiteLookupGeneration = 0
    private var monitoredBrowserBundleID: String?
    private let browserWindowObserver = WindowActivityObserver()
    /// Safety net for in-page navigation that never changes the window title. The accessibility
    /// observer covers everything else, so this can be slow and coalescible.
    private static let websiteFallbackPollInterval = 20
    private let terminalPaneFocusProvider: TerminalPaneFocusProviding?
    private var previousBundleID: String?
    /// The application, or the herdr pane inside it, whose layout is remembered next.
    private var previousContextKey: String?
    private var lastUsedInputSourceByContextKey: [String: String] = [:]

    public init(
        store: LayoutPilotStore,
        inputSourceClient: InputSourceClient = SystemInputSourceClient(),
        terminalPaneFocusProvider: TerminalPaneFocusProviding? = nil,
        layoutMemory: LayoutMemory? = nil,
        activeContextProvider: @escaping () -> RecentApplicationContext = {
            let application = NSWorkspace.shared.frontmostApplication
            return RecentApplicationContext(
                applicationName: application?.localizedName ?? "Unknown",
                bundleID: application?.bundleIdentifier ?? "Unknown"
            )
        }
    ) {
        self.store = store
        self.inputSourceClient = inputSourceClient
        self.terminalPaneFocusProvider = terminalPaneFocusProvider
        self.activeContextProvider = activeContextProvider
        self.layoutMemory = layoutMemory
    }

    public func start() {
        guard !isRunning else {
            return
        }

        isRunning = true
        let center = NSWorkspace.shared.notificationCenter
        workspaceNotificationTokens.append(
            center.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.refreshNow()
                }
            }
        )
        defaultNotificationTokens.append(
            NotificationCenter.default.addObserver(
                forName: NSTextInputContext.keyboardSelectionDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.refreshNow()
                }
            }
        )
        refreshNow()
    }

    public func stop() {
        stopWebsiteMonitor()
        let center = NSWorkspace.shared.notificationCenter
        for token in workspaceNotificationTokens {
            center.removeObserver(token)
        }
        workspaceNotificationTokens.removeAll()
        for token in defaultNotificationTokens {
            NotificationCenter.default.removeObserver(token)
        }
        defaultNotificationTokens.removeAll()
        isRunning = false
    }

    public func refreshNow(forceApplyRule: Bool = false) {
        refreshNow(forceApplyRule: forceApplyRule, requestsWebsiteDomain: true)
    }

    public func refreshWebsiteNow() {
        guard store.configuration.isModuleAdded(.layoutSwitching),
              let application = lastExternalApplication,
              BrowserURLService.isBrowser(bundleID: application.bundleID) else {
            return
        }
        requestWebsiteDomainRefresh(for: application)
    }

    private func refreshNow(forceApplyRule: Bool, requestsWebsiteDomain: Bool) {
        let activeContext = activeContextProvider()
        guard Self.isExternalApplication(activeContext) else {
            stopWebsiteMonitor()
            return
        }

        let currentSourceID = inputSourceClient.currentInputSourceID() ?? "Unknown"
        let bundleID = activeContext.bundleID
        let appName = activeContext.applicationName
        let enteredNewContext = previousBundleID == nil || previousBundleID != bundleID
        previousBundleID = bundleID
        let paneFocus = terminalPaneFocusProvider?.terminalPaneFocus(forFrontmostBundleID: bundleID)
        let contextKey = paneFocus?.contextKey ?? bundleID

        if enteredNewContext {
            activeWebsiteDomain = nil
            if let previousApplication = lastExternalApplication {
                rememberRecentApplication(
                    applicationName: previousApplication.applicationName,
                    bundleID: previousApplication.bundleID
                )
            }
        }

        lastExternalApplication = activeContext
        updateWebsiteMonitor(for: activeContext)
        if store.configuration.isModuleAdded(.layoutSwitching),
           requestsWebsiteDomain,
           BrowserURLService.isBrowser(bundleID: bundleID) {
            requestWebsiteDomainRefresh(for: activeContext)
        }

        let enteredNewLayoutContext = rememberLastUsedInputSource(
            currentSourceID,
            forPreviousContextBeforeActivating: contextKey
        )

        enterLayoutContext(bundleID: bundleID, paneFocus: paneFocus, isNew: enteredNewContext || enteredNewLayoutContext)

        guard store.configuration.isLayoutSwitchingActive else {
            rememberCurrentInputSource(currentSourceID, for: contextKey)
            publishSnapshot(AutomationSnapshot(
                frontmostApplicationName: appName,
                frontmostBundleID: bundleID,
                currentInputSourceID: currentSourceID,
                matchedRuleDescription: "Automation disabled",
                lastAction: "Idle"
            ))
            return
        }

        if let domain = activeWebsiteDomain {
            if let matchedWebsiteRule = store.configuration.websiteRules.first(where: { rule in
                rule.isEnabled && (domain == rule.domain || domain.hasSuffix("." + rule.domain))
            }) {
                applyWebsiteRule(
                    matchedWebsiteRule,
                    host: domain,
                    appName: appName,
                    bundleID: bundleID,
                    currentSourceID: currentSourceID,
                    shouldApply: forceApplyRule || enteredNewContext
                )
                return
            }
        }

        if let paneFocus {
            applyTerminalPaneRule(
                paneFocus,
                appName: appName,
                currentSourceID: currentSourceID,
                enteredPane: enteredNewLayoutContext
            )
            return
        }

        guard let rule = store.effectiveRule(for: bundleID, applicationName: appName) else {
            rememberCurrentInputSource(currentSourceID, for: bundleID)
            publishSnapshot(AutomationSnapshot(
                frontmostApplicationName: appName,
                frontmostBundleID: bundleID,
                currentInputSourceID: currentSourceID,
                matchedRuleDescription: "No rule matched",
                lastAction: "No change"
            ))
            return
        }

        switch rule.target {
        case .profile:
            applyProfileRule(
                rule,
                appName: appName,
                bundleID: bundleID,
                currentSourceID: currentSourceID,
                shouldApply: forceApplyRule || enteredNewContext
            )
        case .lastUsed:
            applyLastUsedRule(
                description: "Matched \(rule.applicationName) -> Last Used",
                contextKey: contextKey,
                appName: appName,
                bundleID: bundleID,
                currentSourceID: currentSourceID,
                shouldRestore: enteredNewLayoutContext
            )
        }
    }

    nonisolated static func updatedRecentApplications(
        _ recentApplications: [RecentApplicationContext],
        with application: RecentApplicationContext,
        limit: Int = recentApplicationLimit
    ) -> [RecentApplicationContext] {
        guard isExternalApplication(application) else {
            return recentApplications
        }

        var updated = recentApplications.filter { $0.bundleID != application.bundleID }
        updated.insert(application, at: 0)
        return Array(updated.prefix(limit))
    }

    nonisolated public static func isExternalApplication(_ application: RecentApplicationContext) -> Bool {
        application.bundleID != "Unknown" &&
            application.bundleID != layoutPilotBundleID &&
            !application.bundleID.isEmpty
    }

    nonisolated public static func shouldMonitorWebsite(
        bundleID: String,
        hasEnabledWebsiteRules: Bool
    ) -> Bool {
        hasEnabledWebsiteRules && BrowserURLService.isBrowser(bundleID: bundleID)
    }

    /// Stores the layout the previous context was left on, and reports whether `contextKey`
    /// is a different context from the previous one.
    private func rememberLastUsedInputSource(
        _ currentSourceID: String,
        forPreviousContextBeforeActivating contextKey: String
    ) -> Bool {
        defer { previousContextKey = contextKey }

        guard currentSourceID != "Unknown",
              let previousContextKey,
              previousContextKey != contextKey else {
            return false
        }
        lastUsedInputSourceByContextKey[previousContextKey] = currentSourceID
        return true
    }

    private func rememberCurrentInputSource(_ currentSourceID: String, for contextKey: String) {
        guard currentSourceID != "Unknown", contextKey != "Unknown" else {
            return
        }

        lastUsedInputSourceByContextKey[contextKey] = currentSourceID
    }

    private func rememberRecentApplication(applicationName: String, bundleID: String) {
        let updated = Self.updatedRecentApplications(
            recentApplications,
            with: RecentApplicationContext(applicationName: applicationName, bundleID: bundleID)
        )
        if updated != recentApplications {
            recentApplications = updated
        }
    }

    private func publishSnapshot(_ updatedSnapshot: AutomationSnapshot) {
        guard snapshot != updatedSnapshot else { return }
        snapshot = updatedSnapshot
    }

    private func updateWebsiteMonitor(for application: RecentApplicationContext) {
        let hasEnabledRules = store.configuration.isModuleAdded(.layoutSwitching)
            && store.configuration.websiteRules.contains { $0.isEnabled }
        guard Self.shouldMonitorWebsite(
            bundleID: application.bundleID,
            hasEnabledWebsiteRules: hasEnabledRules || layoutMemory != nil
        ) else {
            stopWebsiteMonitor()
            return
        }

        guard monitoredBrowserBundleID != application.bundleID
            || (hasEnabledRules && websiteRefreshTimer == nil) else {
            return
        }

        stopWebsiteMonitor()
        monitoredBrowserBundleID = application.bundleID

        if let runningApplication = NSWorkspace.shared.frontmostApplication,
           runningApplication.bundleIdentifier == application.bundleID {
            browserWindowObserver.start(pid: runningApplication.processIdentifier) { [weak self] in
                guard let self,
                      self.monitoredBrowserBundleID == application.bundleID else { return }
                self.requestWebsiteDomainRefresh(for: application)
            }
        }

        // Learned layouts follow window and focus changes alone; only explicit rules poll.
        guard hasEnabledRules else { return }
        let timer = DispatchSource.makeTimerSource(queue: websiteLookupQueue)
        timer.schedule(
            deadline: .now() + .seconds(Self.websiteFallbackPollInterval),
            repeating: .seconds(Self.websiteFallbackPollInterval),
            leeway: .seconds(5)
        )
        timer.setEventHandler { [weak self] in
            Task { @MainActor in
                guard let self,
                      self.monitoredBrowserBundleID == application.bundleID,
                      self.lastExternalApplication?.bundleID == application.bundleID else {
                    return
                }
                self.requestWebsiteDomainRefresh(for: application)
            }
        }
        timer.resume()
        websiteRefreshTimer = timer
    }

    private func stopWebsiteMonitor() {
        browserWindowObserver.stop()
        websiteRefreshTimer?.cancel()
        websiteRefreshTimer = nil
        monitoredBrowserBundleID = nil
    }

    private func requestWebsiteDomainRefresh(for application: RecentApplicationContext) {
        guard BrowserURLService.isBrowser(bundleID: application.bundleID),
              let frontmostApp = NSWorkspace.shared.frontmostApplication,
              frontmostApp.bundleIdentifier == application.bundleID else {
            return
        }

        websiteLookupGeneration += 1
        let generation = websiteLookupGeneration
        let requestedAt = Date()
        let processIdentifier = frontmostApp.processIdentifier
        let bundleID = application.bundleID

        websiteLookupQueue.async { [weak self] in
            let domain: String?
            if let app = NSRunningApplication(processIdentifier: processIdentifier),
               let urlString = BrowserURLService.activeURL(for: app) {
                domain = BrowserURLService.domain(from: urlString)
            } else {
                domain = nil
            }

            Task { @MainActor in
                guard let self,
                      generation == self.websiteLookupGeneration,
                      self.lastExternalApplication?.bundleID == bundleID else {
                    return
                }

                let didChange = self.activeWebsiteDomain != domain
                if didChange {
                    self.activeWebsiteDomain = domain
                }

                guard didChange,
                      NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundleID else {
                    return
                }
                self.refreshNow(forceApplyRule: true, requestsWebsiteDomain: false)
                self.applyLearnedWebsiteLayout(field: nil, bundleID: bundleID, requestedAt: requestedAt)
            }
        }
    }

    private func applyProfileRule(
        _ rule: ApplicationLayoutRule,
        appName: String,
        bundleID: String,
        currentSourceID: String,
        shouldApply: Bool
    ) {
        guard let profile = store.profile(for: rule.profileID) else {
            publishSnapshot(AutomationSnapshot(
                frontmostApplicationName: appName,
                frontmostBundleID: bundleID,
                currentInputSourceID: currentSourceID,
                matchedRuleDescription: "Missing profile \(rule.profileID.uuidString)",
                lastAction: "No change"
            ))
            lastErrorMessage = "Rule found for \(bundleID) but the target profile no longer exists."
            return
        }

        guard shouldApply else {
            rememberCurrentInputSource(currentSourceID, for: bundleID)
            publishSnapshot(AutomationSnapshot(
                frontmostApplicationName: appName,
                frontmostBundleID: bundleID,
                currentInputSourceID: currentSourceID,
                matchedRuleDescription: "Matched \(rule.applicationName) -> \(profile.name)",
                lastAction: "Remembered current layout"
            ))
            lastErrorMessage = nil
            return
        }

        if profile.inputSourceID == currentSourceID {
            publishSnapshot(AutomationSnapshot(
                frontmostApplicationName: appName,
                frontmostBundleID: bundleID,
                currentInputSourceID: currentSourceID,
                matchedRuleDescription: "Matched \(rule.applicationName) -> \(profile.name)",
                lastAction: "Already on \(profile.name)"
            ))
            return
        }

        do {
            try activateInputSource(profile.inputSourceID)
            publishSnapshot(AutomationSnapshot(
                frontmostApplicationName: appName,
                frontmostBundleID: bundleID,
                currentInputSourceID: profile.inputSourceID,
                matchedRuleDescription: "Matched \(rule.applicationName) -> \(profile.name)",
                lastAction: "Switched to \(profile.name)"
            ))
            lastErrorMessage = nil
        } catch {
            publishSnapshot(AutomationSnapshot(
                frontmostApplicationName: appName,
                frontmostBundleID: bundleID,
                currentInputSourceID: currentSourceID,
                matchedRuleDescription: "Matched \(rule.applicationName) -> \(profile.name)",
                lastAction: "Switch failed"
            ))
            lastErrorMessage = error.localizedDescription
        }
    }

    private func applyLastUsedRule(
        description: String,
        contextKey: String,
        appName: String,
        bundleID: String,
        currentSourceID: String,
        shouldRestore: Bool
    ) {
        guard shouldRestore else {
            rememberCurrentInputSource(currentSourceID, for: contextKey)
            publishSnapshot(AutomationSnapshot(
                frontmostApplicationName: appName,
                frontmostBundleID: bundleID,
                currentInputSourceID: currentSourceID,
                matchedRuleDescription: description,
                lastAction: "Remembered current layout"
            ))
            lastErrorMessage = nil
            return
        }

        let learnedSourceID = learnedInputSource(currentSourceID: currentSourceID)
        guard let targetSourceID = learnedSourceID ?? lastUsedInputSourceByContextKey[contextKey] else {
            rememberCurrentInputSource(currentSourceID, for: contextKey)
            publishSnapshot(AutomationSnapshot(
                frontmostApplicationName: appName,
                frontmostBundleID: bundleID,
                currentInputSourceID: currentSourceID,
                matchedRuleDescription: description,
                lastAction: "No last used layout yet"
            ))
            lastErrorMessage = nil
            return
        }

        if targetSourceID == currentSourceID {
            publishSnapshot(AutomationSnapshot(
                frontmostApplicationName: appName,
                frontmostBundleID: bundleID,
                currentInputSourceID: currentSourceID,
                matchedRuleDescription: description,
                lastAction: "Already on last used layout"
            ))
            lastErrorMessage = nil
            return
        }

        do {
            try activateInputSource(targetSourceID)
            rememberCurrentInputSource(targetSourceID, for: contextKey)
            publishSnapshot(AutomationSnapshot(
                frontmostApplicationName: appName,
                frontmostBundleID: bundleID,
                currentInputSourceID: targetSourceID,
                matchedRuleDescription: description,
                lastAction: "Switched to last used layout"
            ))
            lastErrorMessage = nil
        } catch {
            publishSnapshot(AutomationSnapshot(
                frontmostApplicationName: appName,
                frontmostBundleID: bundleID,
                currentInputSourceID: currentSourceID,
                matchedRuleDescription: description,
                lastAction: "Switch failed"
            ))
            lastErrorMessage = error.localizedDescription
        }
    }

    /// A herdr shell pane types commands, so it gets U.S. every time it gains focus. An agent
    /// pane keeps whatever layout it was last left on, independently of the other panes.
    private func applyTerminalPaneRule(
        _ pane: TerminalPaneFocus,
        appName: String,
        currentSourceID: String,
        enteredPane: Bool
    ) {
        guard let agent = pane.agent else {
            let description = "herdr shell pane \(pane.paneID) -> U.S."
            guard enteredPane else {
                publishSnapshot(AutomationSnapshot(
                    frontmostApplicationName: appName,
                    frontmostBundleID: pane.hostBundleID,
                    currentInputSourceID: currentSourceID,
                    matchedRuleDescription: description,
                    lastAction: "Kept current layout"
                ))
                return
            }
            SmartInputService.activatePreferredUSInputSource(using: inputSourceClient)
            let selectedSourceID = inputSourceClient.currentInputSourceID() ?? currentSourceID
            if selectedSourceID != currentSourceID {
                onInputSourceActivated?(selectedSourceID)
            }
            publishSnapshot(AutomationSnapshot(
                frontmostApplicationName: appName,
                frontmostBundleID: pane.hostBundleID,
                currentInputSourceID: selectedSourceID,
                matchedRuleDescription: description,
                lastAction: selectedSourceID == currentSourceID ? "Already on U.S." : "Switched to U.S."
            ))
            lastErrorMessage = nil
            return
        }

        applyLastUsedRule(
            description: "herdr \(agent) pane \(pane.paneID) -> Last Used",
            contextKey: pane.contextKey,
            appName: appName,
            bundleID: pane.hostBundleID,
            currentSourceID: currentSourceID,
            shouldRestore: enteredPane
        )
    }

    private func applyWebsiteRule(
        _ rule: WebsiteLayoutRule,
        host: String,
        appName: String,
        bundleID: String,
        currentSourceID: String,
        shouldApply: Bool
    ) {
        guard let profile = store.profile(for: rule.profileID) else {
            publishSnapshot(AutomationSnapshot(
                frontmostApplicationName: appName,
                frontmostBundleID: bundleID,
                currentInputSourceID: currentSourceID,
                matchedRuleDescription: "Missing profile \(rule.profileID.uuidString)",
                lastAction: "No change"
            ))
            lastErrorMessage = "Rule found for website \(host) but the target profile no longer exists."
            return
        }

        guard shouldApply else {
            rememberCurrentInputSource(currentSourceID, for: bundleID)
            publishSnapshot(AutomationSnapshot(
                frontmostApplicationName: appName,
                frontmostBundleID: bundleID,
                currentInputSourceID: currentSourceID,
                matchedRuleDescription: "Matched website \(host) -> \(profile.name)",
                lastAction: "Remembered current layout"
            ))
            lastErrorMessage = nil
            return
        }

        if profile.inputSourceID == currentSourceID {
            publishSnapshot(AutomationSnapshot(
                frontmostApplicationName: appName,
                frontmostBundleID: bundleID,
                currentInputSourceID: currentSourceID,
                matchedRuleDescription: "Matched website \(host) -> \(profile.name)",
                lastAction: "Already on \(profile.name)"
            ))
            return
        }

        do {
            try activateInputSource(profile.inputSourceID)
            publishSnapshot(AutomationSnapshot(
                frontmostApplicationName: appName,
                frontmostBundleID: bundleID,
                currentInputSourceID: profile.inputSourceID,
                matchedRuleDescription: "Matched website \(host) -> \(profile.name)",
                lastAction: "Switched to \(profile.name)"
            ))
            lastErrorMessage = nil
        } catch {
            publishSnapshot(AutomationSnapshot(
                frontmostApplicationName: appName,
                frontmostBundleID: bundleID,
                currentInputSourceID: currentSourceID,
                matchedRuleDescription: "Matched website \(host) -> \(profile.name)",
                lastAction: "Switch failed"
            ))
            lastErrorMessage = error.localizedDescription
        }
    }

    // MARK: - Learned layouts

    /// Tells the memory where typing happens now. A site is only known once the browser
    /// has been asked, see `focusedFieldChanged`.
    private func enterLayoutContext(bundleID: String, paneFocus: TerminalPaneFocus?, isNew: Bool) {
        guard let layoutMemory else { return }
        if let paneFocus {
            layoutMemory.enter(paneFocus.agent.map {
                LayoutContextResolver.agent($0, paneContextKey: paneFocus.contextKey)
            })
        } else if BrowserURLService.isBrowser(bundleID: bundleID) {
            if isNew { layoutMemory.enter(nil) }
        } else if HerdrPaneMonitor.hostBundleIDs.contains(bundleID) {
            layoutMemory.enter(nil)
        } else {
            layoutMemory.enter(LayoutContextResolver.application(bundleID: bundleID))
        }
    }

    private func learnedInputSource(currentSourceID: String) -> String? {
        guard let layoutMemory, let context = layoutMemory.activeContext else { return nil }
        switch layoutMemory.choice(for: context) {
        case .layout(let sourceID):
            return sourceID
        case .latin:
            return Self.latinInputSource(currentSourceID: currentSourceID, client: inputSourceClient)
        case nil:
            return nil
        }
    }

    /// The current layout when it is already Latin, otherwise the preferred enabled one.
    static func latinInputSource(currentSourceID: String, client: InputSourceClient) -> String? {
        let preferred = ["com.apple.keylayout.ABC", "com.apple.keylayout.US"]
        if preferred.contains(currentSourceID) { return currentSourceID }
        let available = client.availableInputSources().map(\.sourceID)
        return preferred.first(where: available.contains)
    }

    /// Focus may have moved to another field or page of the frontmost browser.
    public func focusedFieldChanged(_ field: FocusedField, bundleID: String, requestedAt: Date) {
        guard layoutMemory != nil,
              lastExternalApplication?.bundleID == bundleID,
              activeContextProvider().bundleID == bundleID else { return }

        if let pageURL = field.pageURL {
            let domain = BrowserURLService.domain(from: pageURL)
            if activeWebsiteDomain != domain {
                // Newer than any address lookup still running.
                websiteLookupGeneration += 1
                activeWebsiteDomain = domain
                refreshNow(forceApplyRule: true, requestsWebsiteDomain: false)
            }
            applyLearnedWebsiteLayout(field: field, bundleID: bundleID, requestedAt: requestedAt)
        } else if field.kind == .text {
            // The address bar: what is typed there says nothing about the page behind it.
            layoutMemory?.enter(nil)
        }
    }

    /// Selects the layout learned for the focused field or site, once on entering it.
    private func applyLearnedWebsiteLayout(field: FocusedField?, bundleID: String, requestedAt: Date) {
        guard let layoutMemory else { return }
        guard let domain = activeWebsiteDomain else {
            layoutMemory.enter(nil)
            return
        }
        let context = LayoutContextResolver.website(host: domain, field: field)
        guard context != layoutMemory.activeContext else { return }
        layoutMemory.enter(context)
        SmartInputTraceLog.shared.record(.init(
            sequence: SmartInputTraceLog.shared.nextSequence(),
            phase: "state_change",
            decision: "learned_layout_context",
            bundleID: bundleID,
            details: [
                "context": context.keys.first ?? "",
                "choice": layoutMemory.choice(for: context).map { "\($0)" } ?? "none",
                "typedAlready": String(layoutMemory.hasTyped(since: requestedAt)),
            ]
        ))

        // Never switch under the user's fingers, and never against a rule they wrote.
        guard store.configuration.isLayoutSwitchingActive,
              !layoutMemory.hasTyped(since: requestedAt),
              !store.configuration.websiteRules.contains(where: { rule in
                  rule.isEnabled && (domain == rule.domain || domain.hasSuffix("." + rule.domain))
              }),
              store.effectiveRule(for: bundleID, applicationName: "")?.target == .lastUsed,
              let currentSourceID = inputSourceClient.currentInputSourceID(),
              let targetSourceID = learnedInputSource(currentSourceID: currentSourceID),
              targetSourceID != currentSourceID else { return }
        do {
            try activateInputSource(targetSourceID)
            rememberCurrentInputSource(targetSourceID, for: bundleID)
            publishSnapshot(AutomationSnapshot(
                frontmostApplicationName: lastExternalApplication?.applicationName ?? bundleID,
                frontmostBundleID: bundleID,
                currentInputSourceID: targetSourceID,
                matchedRuleDescription: "Learned for \(domain)",
                lastAction: "Switched to the layout typed here"
            ))
            lastErrorMessage = nil
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    private func activateInputSource(_ sourceID: String) throws {
        try inputSourceClient.activateInputSource(withID: sourceID)
        onInputSourceActivated?(sourceID)
    }
}

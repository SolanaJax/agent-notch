import AgentNotchCore
import AppKit
import Combine
import SwiftUI

@MainActor
final class OverlayController: ObservableObject {
    @Published private(set) var notchVisible = false
    @Published private(set) var selectedProviderID: String?
    @Published private(set) var snapshot = DashboardSnapshot.empty
    @Published private(set) var accessibilityGranted = false
    private var accessibilityPrompted = false
    @Published private(set) var completionNotice: CompletionNotice?
    /// The first-launch callout is up and holding the notch open.
    @Published private(set) var welcomeVisible = false
    /// Vertical position of the popout tail, 0...1 from the top of the card, so it
    /// keeps pointing at its notch gauge even when the card is clamped to the screen.
    @Published private(set) var popoutTailRatio: CGFloat = 0.5
    /// Pinned keeps the notch and its card open instead of dismissing on pointer exit.
    @Published private(set) var isPinned = false
    @Published private(set) var detachedProviderIDs: Set<String> = []
    /// True while an open card is swapping providers, so the content cross-fades
    /// instead of popping while the panel itself is moving.
    @Published private(set) var popoutIsSwitching = false
    /// Enabled providers, in notch order.
    @Published private(set) var providers: [any ProviderPlugin] = []
    /// Where the notice's tail points along its top edge, in the menu bar placement.
    @Published private(set) var toastTailRatio: CGFloat = 0.5
    /// The display's own notch on the screen the top-edge bar hangs from, when that
    /// placement is chosen and the display has one. Nil otherwise.
    @Published private(set) var hardwareNotch: CGSize?

    let settingsModel: SettingsModel
    var settings: AppSettings { settingsModel.settings }
    var placement: NotchPlacement { settings.notch.placement }
    /// Which side a card's tail is on for the current placement.
    var tail: TailSide { TailSide(placement) }
    private var isMenuBar: Bool { placement == .menuBar }
    private var isTop: Bool { placement == .top }

    /// Length of the top-edge bar: room for the rings, and never narrower than the
    /// display's notch plus a corner each side, so the bar reads as that notch grown
    /// rather than as a tab hanging under it.
    var topLength: CGFloat {
        NotchMetrics.length(count: providers.count, minimum: (hardwareNotch?.width ?? 0) + 2 * NotchMetrics.cornerRadius)
    }

    /// Depth of the top-edge bar: the hardware notch's band, which is a hole in the
    /// screen and holds nothing, then the rings below it.
    var topDepth: CGFloat { (hardwareNotch?.height ?? 0) + NotchMetrics.depth }

    private let scanner: SessionScanner
    private let liveUsage: LiveUsageService
    private let settingsWindow = SettingsWindowController()
    private let statusItems = StatusItemController()
    private var outsideClickMonitor: Any?
    private var watcher: TranscriptWatcher?
    private var notchPanel: NSPanel?
    private var popoutPanel: NSPanel?
    private var completionPanel: NSPanel?
    private var welcomePanel: NSPanel?
    private var detachedPanel: NSPanel?
    private weak var detachedHost: (any WindowDragRegionHosting)?
    private var refreshTask: Task<Void, Never>?
    private var scanTask: Task<Void, Never>?
    private var liveTask: Task<Void, Never>?
    private var refreshPending = false
    private var liveCache: [String: LiveUsage] = [:]
    private var lastWorkingIDs: Set<String> = []
    private var lastTable: ProcessTable?
    private var watchedPaths: [String] = []
    private var lastWatchCheck = Date.distantPast
    private var scanStartedAt = Date.distantPast
    /// Windows change far less often than transcripts, so a scan may match against
    /// a list up to five seconds old instead of paying AX IPC every time.
    private var windowCache: (at: Date, granted: Bool, windows: [HostWindow])?
    private var dismissTask: Task<Void, Never>?
    private var completionDismissTask: Task<Void, Never>?
    private var completionQueue: [CompletionNotice] = []
    private var completionTracker = CompletionTracker()
    private var pointerOverNotch = false
    private var pointerOverPopout = false
    private var subscriptions: Set<AnyCancellable> = []
    private var lastDockCheck = Date.distantPast
    /// The settings the overlay last applied, so a change handler can see what moved.
    private var appliedSettings: AppSettings
    /// Scans are numbered so a scan cancelled as stalled cannot free the gate for the
    /// one that replaced it when it finally returns.
    private var scanGeneration = 0
    private var firstScanDone = false

    private var notchSize: NSSize {
        isTop
            ? NSSize(width: topLength, height: topDepth)
            : NSSize(width: NotchMetrics.width, height: NotchMetrics.height(count: providers.count))
    }

    /// The hotspot the notch folds to. On a side edge a thin strip the slab's height.
    /// On the top edge the hardware notch itself, which is invisible because it is a
    /// hole, plus a strip below it for the pointer to find; on a display without a
    /// notch, the strip alone, under the menu bar.
    private var hiddenNotchSize: NSSize {
        guard isTop else { return NSSize(width: NotchMetrics.hiddenWidth, height: NotchMetrics.height(count: providers.count)) }
        return NSSize(width: hardwareNotch?.width ?? topLength, height: (hardwareNotch?.height ?? 0) + NotchMetrics.hiddenWidth)
    }
    private let popoutSize = NSSize(width: PopoutMetrics.width, height: PopoutMetrics.maximumHeight)
    private let completionSize = NSSize(width: ToastMetrics.width, height: ToastMetrics.height + ToastMetrics.tailAllowance)
    private let welcomeSize = NSSize(width: WelcomeMetrics.width, height: WelcomeMetrics.height + WelcomeMetrics.tailAllowance)

    init(settingsModel: SettingsModel = SettingsModel()) {
        self.settingsModel = settingsModel
        appliedSettings = settingsModel.settings
        scanner = SessionScanner(plugins: settingsModel.plugins)
        liveUsage = LiveUsageService(plugins: settingsModel.plugins)
        providers = ProviderRegistry.enabled(settingsModel.settings, from: settingsModel.plugins)
        isPinned = settingsModel.settings.notch.alwaysVisible
        detachedProviderIDs = Set(providers.map(\.id))
    }

    func plugin(_ id: String) -> (any ProviderPlugin)? {
        ProviderRegistry.plugin(id, from: settingsModel.plugins)
    }

    func start() {
        NSApp.setActivationPolicy(.accessory)
        lastDockCheck = .now
        applyNotchWidth(dock: settings.notch.followDock ? DockGeometry.thickness() : nil)

        let notch = makePanel(size: hiddenNotchSize)
        notch.contentView = hostingView(NotchView(model: self))
        notchPanel = notch
        applyPlacement()

        let popout = makePanel(size: popoutSize)
        popout.contentView = hostingView(AgentPopoverView(model: self))
        popoutPanel = popout

        let completion = makePanel(size: completionSize)
        // The notice is one target, so the panel answers the press directly. Inside
        // SwiftUI the glass surface is clipped to its card shape, which left the
        // trailing edge of the notice, the chevron included, refusing clicks.
        let completionHost = hostingView(CompletionToastView(model: self))
        completionHost.onPress = { [weak self] in self?.focusCompletion() }
        completion.contentView = completionHost
        completionPanel = completion

        let welcome = makePanel(size: welcomeSize)
        let welcomeHost = hostingView(WelcomeCalloutView(model: self))
        welcomeHost.onPress = { [weak self] in self?.dismissWelcome() }
        welcome.contentView = welcomeHost
        welcomePanel = welcome

        // Transcript changes drive the scan; the timer is only a fallback.
        let watcher = TranscriptWatcher { [weak self] paths in
            Task { @MainActor in self?.transcriptsChanged(paths) }
        }
        let watchTargets = watchedDirectories()
        watcher.start(paths: watchTargets)
        watchedPaths = watchTargets.map(\.path)
        self.watcher = watcher

        // Debounced: a keystroke in a settings text field is a change, and each
        // change re-derives providers, rewatches directories and rescans.
        settingsModel.$settings
            .dropFirst()
            .removeDuplicates()
            .debounce(for: .milliseconds(150), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.settingsChanged() }
            .store(in: &subscriptions)

        // Displays come and go, and the Dock can change edges; every panel is placed
        // again from the new geometry.
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.screenParametersChanged() }
        }
        // Sleep stops every clock this app keeps. Waking is the one moment the
        // process table, the window list and the meters are all certain to be stale,
        // so each is asked again at once instead of on its own timer, which could
        // leave a session that died overnight on the card for another twenty seconds
        // and the quota an hour out of date for five minutes.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.wokeFromSleep() }
        }

        refresh()
        // After the panels have settled on screen, not in the same frame they appear.
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            self?.showWelcomeIfNeeded()
        }
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(20))
                self?.settingsModel.reloadIfChanged()
                self?.breakStalledScan()
                self?.refresh()
            }
        }
        // The network quota lookup runs on its own clock. Awaiting it inside the scan
        // meant a slow request delayed every transcript update behind it.
        liveTask = Task { [weak self, liveUsage] in
            // Seed from the last run before the first fetch, so a restart with fresh
            // numbers never touches the keychain.
            await liveUsage.restore()
            let restored = await liveUsage.current()
            await MainActor.run { self?.applyLiveUsage(restored) }
            while !Task.isCancelled {
                let (accounts, interval) = await MainActor.run { (self?.snapshot.accounts ?? [], self?.settings.advanced.usageRefresh ?? 300) }
                let live = await liveUsage.refreshIfNeeded(accounts: accounts, interval: interval)
                await MainActor.run { self?.applyLiveUsage(live) }
                // Check back promptly until the first scan has found the accounts, so
                // usage appears seconds after launch rather than a minute. After that
                // a Mac with no login installed waits the full minute, not two seconds.
                let settle = await MainActor.run { self?.firstScanDone ?? true }
                try? await Task.sleep(for: .seconds(accounts.isEmpty && !settle ? 2 : 60))
            }
        }
    }

    private func watchedDirectories() -> [URL] {
        SessionScanner.watchedDirectories(settings: settings, plugins: settingsModel.plugins, contextWindows: settingsModel.contextWindows)
    }

    /// Applies a settings change made in the window or in the file.
    private func settingsChanged() {
        let previous = appliedSettings
        let current = settings
        // The controller's own writes (the Dock-mirrored width, the pin, the welcome
        // flag) already updated `appliedSettings`; re-applying them would cost a
        // rescan and an AX window enumeration for nothing.
        guard current != previous else { return }
        appliedSettings = current
        providers = ProviderRegistry.enabled(current, from: settingsModel.plugins)
        detachedProviderIDs = detachedProviderIDs.intersection(providers.map(\.id))
        if detachedProviderIDs.isEmpty { detachedProviderIDs = Set(providers.map(\.id)) }
        // A card for a provider that was just disabled, or one open while the
        // placement changes, is closed rather than left as an invisible panel that
        // swallows clicks.
        if let selectedProviderID, !providers.contains(where: { $0.id == selectedProviderID }) { hideInteraction(force: true) }
        if previous.notch.placement != current.notch.placement {
            hideInteraction(force: true)
            dismissCompletion()
            dismissWelcome()
        }
        if previous.notch.alwaysVisible != current.notch.alwaysVisible {
            isPinned = current.notch.alwaysVisible
            if isPinned { dismissTask?.cancel() } else { scheduleDismissal() }
        }
        if current.notch.followDock, !isMenuBar {
            // Read the Dock now rather than on the next scan, so turning "match the
            // Dock" back on snaps the width at once. The read is blocking IPC, so it
            // runs off the main actor.
            Task { [weak self] in
                let thickness = await Task.detached(priority: .userInitiated) { DockGeometry.thickness() }.value
                self?.applyNotchWidth(dock: thickness)
            }
        } else {
            applyNotchWidth(dock: nil)
        }
        applyPlacement()
        if let selectedProviderID { positionPopout(for: selectedProviderID) }
        sizeDetachedPanel(placeIfNeeded: false)
        lastWatchCheck = .distantPast
        rewatchIfNeeded()
        windowCache = nil
        refresh()
    }

    /// Shows the notch on its edge, or one status item per provider in the menu bar,
    /// and takes the other down.
    private func applyPlacement() {
        if isMenuBar {
            notchVisible = false
            notchPanel?.orderOut(nil)
            statusItems.sync(providers: providers, model: self, showPercentage: settings.notch.menuBarPercentage)
            if outsideClickMonitor == nil {
                // A click anywhere else closes the card, as a menu bar card should.
                // Global monitors see only other applications' clicks, so a click on
                // the card or on another of our status items is not affected.
                outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
                    Task { @MainActor in
                        guard let self, self.isMenuBar, self.selectedProviderID != nil else { return }
                        self.hideInteraction(force: true)
                    }
                }
            }
        } else {
            statusItems.removeAll()
            if let outsideClickMonitor { NSEvent.removeMonitor(outsideClickMonitor) }
            outsideClickMonitor = nil
            if isPinned { notchVisible = true }
            positionNotch()
            notchPanel?.orderFrontRegardless()
        }
    }

    /// A scan that has run far longer than any real one is treated as lost, and its
    /// gate is forced open. A full scan takes well under a second, so a minute is
    /// only ever reached by something that will not finish.
    private func breakStalledScan() {
        guard let scanTask, Date.now.timeIntervalSince(scanStartedAt) > 60 else { return }
        scanTask.cancel()
        self.scanTask = nil
        refreshPending = false
    }

    private func applyLiveUsage(_ live: [String: LiveUsage]) {
        guard live != liveCache else { return }
        liveCache = live
        refresh()
    }

    /// Keeps the notch the same thickness as the Dock, or at the width the settings
    /// fix. The Dock read is blocking IPC, so the scan path runs it on a worker
    /// thread and only the result is applied here.
    private func applyNotchWidth(dock: CGFloat?) {
        let wanted: CGFloat = settings.notch.followDock ? (dock ?? NotchMetrics.width) : CGFloat(settings.notch.width)
        // While matching the Dock, the width setting mirrors the Dock's value, so the
        // slider shows the real size and is the baseline when matching is turned off.
        if settings.notch.followDock, let dock {
            let mirrored = min(max(Double(dock), 40), 120)
            if abs(mirrored - settings.notch.width) > 0.5 {
                settingsModel.settings.notch.width = mirrored
                appliedSettings.notch.width = mirrored
            }
        }
        guard abs(NotchMetrics.width - wanted) > 0.5 else { return }
        NotchMetrics.width = wanted
        guard !isMenuBar else { return }
        positionNotch()
        if let selectedProviderID { positionPopout(for: selectedProviderID) }
    }

    /// Asks the usage endpoints out of turn, so meters move seconds after a run
    /// finishes instead of on the refresh clock.
    private func refreshLiveUsage(minimumInterval: TimeInterval? = nil) {
        Task { [weak self, liveUsage] in
            let (accounts, interval) = await MainActor.run { (self?.snapshot.accounts ?? [], self?.settings.advanced.usageRefresh ?? 300) }
            let live = await liveUsage.refreshIfNeeded(accounts: accounts, interval: interval, minimumInterval: minimumInterval)
            await MainActor.run { self?.applyLiveUsage(live) }
        }
    }

    /// Picks up directories created after launch: a new login, the first Codex
    /// session, the harness's temporary root.
    private func rewatchIfNeeded() {
        let now = Date.now
        guard now.timeIntervalSince(lastWatchCheck) >= 60 else { return }
        lastWatchCheck = now
        let targets = watchedDirectories()
        let paths = targets.map(\.path)
        guard paths != watchedPaths else { return }
        watchedPaths = paths
        watcher?.start(paths: targets)
    }

    /// The temporary root is watched only for command output files. Everything else
    /// under it is written constantly by running sessions and would otherwise
    /// trigger a scan per write.
    private func transcriptsChanged(_ paths: [String]) {
        let temporaryRoot = ClaudeWorkProbe.temporaryRoot.path
        let relevant = paths.contains { path in
            // FSEvents reports resolved paths, so /tmp can arrive as /private/tmp.
            let isTemporary = path.hasPrefix(temporaryRoot) || path.hasPrefix("/private" + temporaryRoot)
            return !isTemporary || path.contains("/tasks/")
        }
        // An empty list means the stream could not say what changed; scan to be safe.
        guard paths.isEmpty || relevant else { return }
        refresh()
    }

    func refresh() {
        // Coalesce instead of dropping: a scan requested while one is running used to
        // be discarded, so a burst of writes could leave the newest state unread.
        guard scanTask == nil else {
            refreshPending = true
            return
        }
        scanStartedAt = .now
        scanGeneration += 1
        let generation = scanGeneration
        let settings = self.settings
        let contextWindows = settingsModel.contextWindows
        let knownApps = settingsModel.knownApps
        let plugins = ProviderRegistry.enabled(settings, from: settingsModel.plugins)
        let dockDue = settings.notch.followDock && settings.notch.placement != .menuBar && Date.now.timeIntervalSince(lastDockCheck) >= 5
        if dockDue { lastDockCheck = .now }
        let cachedWindows: (granted: Bool, windows: [HostWindow])? = windowCache.flatMap {
            Date.now.timeIntervalSince($0.at) < 5 ? (granted: $0.granted, windows: $0.windows) : nil
        }
        scanTask = Task { [weak self, scanner] in
            // Releasing the gate is deferred so that every exit path frees it. An
            // early return that left `scanTask` set closed this gate permanently.
            defer { self?.finishScan(generation) }
            let apps = cachedWindows == nil ? WorkspaceFocuser.appRefs(knownApps: knownApps) : []
            // The AX reads are blocking IPC into the Dock and each application, so
            // they run on a worker thread rather than on the main actor.
            let side = await Task.detached(priority: .utility) { () -> (granted: Bool, windows: [HostWindow], table: ProcessTable?, dock: CGFloat?) in
                let dock = dockDue ? DockGeometry.thickness() : nil
                let table = ProcessTable.read(plugins: plugins)
                if let cachedWindows { return (cachedWindows.granted, cachedWindows.windows, table, dock) }
                let granted = WorkspaceFocuser.accessibilityAllowed()
                let windows = granted ? WorkspaceFocuser.openWindows(apps: apps) : []
                return (granted, windows, table, dock)
            }.value
            let discovered = await scanner.scan(.init(settings: settings, contextWindows: contextWindows, table: side.table, now: .now))
            guard let self, !Task.isCancelled else { return }
            if cachedWindows == nil { windowCache = (Date.now, side.granted, side.windows) }
            if let thickness = side.dock { applyNotchWidth(dock: thickness) }
            if accessibilityGranted != side.granted { accessibilityGranted = side.granted }
            lastTable = side.table
            let sessions = discovered.sessions.map { session in
                side.windows.first(where: { WindowMatching.matches($0, session: session) }).map { session.matched(to: $0) } ?? session
            }
            // A session is listed when something shows it is open: a matched window,
            // a live agent process, or recent activity the table could not rule on.
            let shown = sessions.filter { $0.window != nil || $0.processIdentifier != nil || $0.state != .idle }
            let activeSnapshot = DashboardSnapshot(
                sessions: shown.sorted { $0.lastActive > $1.lastActive },
                usageSource: sessions,
                scannedAt: discovered.scannedAt,
                cachedQuotaFetchedAt: discovered.cachedQuotaFetchedAt,
                live: liveCache,
                accounts: discovered.accounts
            )
            // Publish only real changes: an unchanged snapshot re-rendered every
            // surface on every scan, hidden panels included.
            if !snapshot.isEquivalent(to: activeSnapshot) {
                snapshot = activeSnapshot
                resizeOpenPopoutIfNeeded()
                sizeDetachedPanel(placeIfNeeded: false)
                if isMenuBar { statusItems.sync(providers: providers, model: self, showPercentage: settings.notch.menuBarPercentage) }
            }
            let notices = completionTracker.ingest(activeSnapshot.sessions).filter {
                $0.kind == .finished ? settings.notices.finished : settings.notices.waiting
            }
            enqueueCompletions(notices)
            withdrawStaleWaits(in: activeSnapshot.sessions)
            // A session that just stopped working has spent quota, so the meters are
            // asked for fresh numbers right away.
            let workingIDs = Set(sessions.filter { $0.state == .working }.map(\.id))
            if !lastWorkingIDs.subtracting(workingIDs).isEmpty {
                refreshLiveUsage(minimumInterval: 30)
            }
            lastWorkingIDs = workingIDs
            firstScanDone = true
            rewatchIfNeeded()
        }
    }

    /// Everything cached is suspect after sleep: windows, the Dock, the directories
    /// worth watching, and the meters. A pause an endpoint asked for still stands.
    private func wokeFromSleep() {
        windowCache = nil
        lastWatchCheck = .distantPast
        lastDockCheck = .distantPast
        refresh()
        refreshLiveUsage(minimumInterval: 0)
    }

    private func screenParametersChanged() {
        windowCache = nil
        positionNotch()
        if let selectedProviderID { positionPopout(for: selectedProviderID) }
        if completionNotice != nil { positionCompletion() }
        if welcomeVisible { positionWelcome() }
        if let detachedPanel, detachedPanel.isVisible, let screen = NSScreen.screens.first(where: { $0.frame.intersects(detachedPanel.frame) }) ?? NSScreen.main {
            var frame = detachedPanel.frame
            let visible = screen.visibleFrame
            frame.origin.x = min(max(frame.origin.x, visible.minX), visible.maxX - frame.width)
            frame.origin.y = min(max(frame.origin.y, visible.minY), visible.maxY - frame.height)
            detachedPanel.setFrame(frame, display: true)
        }
    }

    /// Frees the scan gate and runs whatever was requested while it was closed. A scan
    /// that was cancelled as stalled and returns late does not free the gate for its
    /// replacement.
    private func finishScan(_ generation: Int) {
        guard generation == scanGeneration else { return }
        scanTask = nil
        guard refreshPending else { return }
        refreshPending = false
        refresh()
    }

    func setNotchHover(_ isHovering: Bool) {
        guard !isMenuBar else { return }
        pointerOverNotch = isHovering
        if isHovering {
            // The callout asked for exactly this; it has done its job.
            dismissWelcome()
            dismissTask?.cancel()
            revealNotch()
        } else {
            scheduleDismissal()
        }
    }

    func setPopoutHover(_ isHovering: Bool) {
        pointerOverPopout = isHovering
        if isHovering {
            dismissTask?.cancel()
        } else {
            scheduleDismissal()
        }
    }

    /// Pinning does one thing: the notch and its card stop closing when the pointer
    /// leaves. It is independent of the floating window, which has its own button.
    func togglePin() {
        isPinned.toggle()
        settingsModel.settings.notch.alwaysVisible = isPinned
        appliedSettings.notch.alwaysVisible = isPinned
        if isPinned {
            dismissTask?.cancel()
            if !isMenuBar { revealNotch() }
        } else {
            scheduleDismissal()
        }
    }

    /// A menu bar item was clicked: open its card, or close it if it is the open one.
    func toggleMenuBarPopout(for providerID: String) {
        if selectedProviderID == providerID, popoutPanel?.isVisible == true {
            hideInteraction(force: true)
        } else {
            showPopout(for: providerID)
        }
    }

    /// Opens the cards in their own floating window. It sits above other windows and
    /// never takes focus, so a long run stays visible while the editor is in use.
    func detach(_ providerID: String) {
        detachedProviderIDs = [providerID]
        let panel = detachedPanel ?? makeDetachedPanel()
        detachedPanel = panel
        // A window last placed on a display that has since gone is placed afresh.
        if !NSScreen.screens.contains(where: { $0.visibleFrame.intersects(panel.frame) }) { panel.setFrameOrigin(.zero) }
        sizeDetachedPanel(placeIfNeeded: true)
        panel.orderFrontRegardless()
        selectedProviderID = nil
        pointerOverPopout = false
        hidePopout()
        scheduleDismissal()
    }

    /// The one strip of the floating window that drags it.
    func setDetachedDragRegion(_ rect: CGRect) {
        detachedHost?.dragRegion = rect
    }

    func toggleDetached(_ providerID: String) {
        var ids = detachedProviderIDs
        if ids.contains(providerID) { ids.remove(providerID) } else { ids.insert(providerID) }
        guard !ids.isEmpty else { return }
        setDetached(ids)
    }

    func setDetached(_ providerIDs: Set<String>) {
        detachedProviderIDs = providerIDs
        sizeDetachedPanel(placeIfNeeded: false)
    }

    func closeDetached() {
        detachedPanel?.orderOut(nil)
    }

    func showSettings() {
        settingsWindow.show(model: self)
    }

    private func makeDetachedPanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: DetachedMetrics.width, height: 400),
            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        // Floating, not statusBar: above ordinary windows but never over the menu bar.
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        let host = hostingView(DetachedWindowView(model: self))
        detachedHost = host
        panel.contentView = host
        return panel
    }

    private func sizeDetachedPanel(placeIfNeeded: Bool) {
        guard let detachedPanel else { return }
        let size = NSSize(
            width: DetachedMetrics.width,
            height: DetachedMetrics.height(for: detachedProviderIDs, in: snapshot, providers: providers)
        )
        var frame = detachedPanel.frame
        // Grow downward from the existing top edge so the window does not appear to
        // jump when the selection changes.
        let top = placeIfNeeded && frame.origin == .zero ? nil : frame.maxY
        frame.size = size
        if let top {
            frame.origin.y = top - size.height
        } else if let screen {
            let visible = screen.visibleFrame
            switch placement {
            case .left:
                frame.origin = CGPoint(x: visible.minX + NotchMetrics.width + 24, y: visible.midY - size.height / 2)
            case .right:
                frame.origin = CGPoint(x: visible.maxX - NotchMetrics.width - 24 - size.width, y: visible.midY - size.height / 2)
            case .top:
                frame.origin = CGPoint(x: screen.frame.midX - size.width / 2, y: topEdge(of: screen) - topDepth - 24 - size.height)
            case .menuBar:
                frame.origin = CGPoint(x: visible.maxX - 24 - size.width, y: visible.maxY - 24 - size.height)
            }
        }
        detachedPanel.setFrame(frame, display: true)
    }

    func showPopout(for providerID: String) {
        dismissTask?.cancel()
        if !isMenuBar { revealNotch() }
        selectedProviderID = providerID
        positionPopout(for: providerID)
        popoutPanel?.orderFrontRegardless()
    }

    private func hidePopout() {
        guard let popoutPanel, popoutPanel.isVisible else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.exitDuration) { [weak self] in
            guard self?.selectedProviderID == nil else { return }
            self?.popoutPanel?.orderOut(nil)
        }
    }

    /// A click that could not raise the exact window asks for Accessibility, once
    /// per launch. Without the grant the click only activates the editor, and when
    /// the editor is already in front the user sees nothing happen at all.
    func focus(_ session: AgentSession) {
        let outcome = WorkspaceFocuser.focus(session, table: lastTable, knownApps: settingsModel.knownApps, apps: settings.apps)
        guard outcome != .raisedWindow, !accessibilityGranted, !accessibilityPrompted else { return }
        accessibilityPrompted = true
        _ = WorkspaceFocuser.accessibilityAllowed(prompt: true)
    }

    /// SwiftUI `Menu` and `contextMenu` do not present from a borderless,
    /// non-activating panel, so the controls are an AppKit menu popped up on
    /// right-click anywhere in the overlay.
    func presentControls(for event: NSEvent, in view: NSView) {
        let menu = NSMenu()
        menu.addItem(withTitle: "Refresh usage now", action: #selector(handleRefresh), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Settings…", action: #selector(handleSettings), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Open Accessibility Settings", action: #selector(handleAccessibility), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Agent Notch", action: #selector(handleQuit), keyEquivalent: "").target = self
        NSMenu.popUpContextMenu(menu, with: event, for: view)
    }

    @objc private func handleRefresh() {
        Task { [weak self, liveUsage] in
            await liveUsage.resetCredentialBackoff()
            let (accounts, interval) = await MainActor.run { (self?.snapshot.accounts ?? [], self?.settings.advanced.usageRefresh ?? 300) }
            let live = await liveUsage.refreshIfNeeded(accounts: accounts, interval: interval)
            await MainActor.run { self?.applyLiveUsage(live) }
        }
        windowCache = nil
        refresh()
    }
    @objc private func handleSettings() { showSettings() }
    @objc private func handleAccessibility() { requestAccessibility() }
    @objc private func handleQuit() { quit() }

    func focusCompletion() {
        guard let completionNotice else { return }
        focus(completionNotice.session)
        dismissCompletion()
    }

    func requestAccessibility() {
        _ = WorkspaceFocuser.accessibilityAllowed(prompt: true)
        WorkspaceFocuser.openAccessibilitySettings()
    }

    func quit() { NSApp.terminate(nil) }

    /// A scan can add or drop a meter while the card is open; only move the panel
    /// when that actually changes its size.
    private func resizeOpenPopoutIfNeeded() {
        guard let selectedProviderID, let popoutPanel, popoutPanel.isVisible else { return }
        let wanted = popoutSize(for: selectedProviderID)
        let current = popoutPanel.frame.size
        guard abs(wanted.height - current.height) > 0.5 || abs(wanted.width - current.width) > 0.5 else { return }
        positionPopout(for: selectedProviderID)
    }

    private func revealNotch() {
        guard !notchVisible, !isMenuBar else { return }
        // Grow the container first so the content has room to animate into.
        notchVisible = true
        positionNotch()
    }

    private func scheduleDismissal() {
        guard !pointerOverNotch, !pointerOverPopout, !welcomeVisible else { return }
        // In the menu bar a pinned card stays until clicked away.
        if isMenuBar, isPinned { return }
        dismissTask?.cancel()
        dismissTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled, let self, !self.pointerOverNotch, !self.pointerOverPopout else { return }
            self.hideInteraction()
        }
    }

    private func hideInteraction(force: Bool = false) {
        // Pinning holds the notch open, and only the notch. The card still closes when
        // the pointer leaves; the detach button is there for a card that should stay.
        // In the menu bar the pin holds the card instead, until a click elsewhere.
        if isMenuBar, isPinned, !force { return }
        selectedProviderID = nil
        pointerOverPopout = false
        if !isPinned || isMenuBar { notchVisible = false }
        // Keep the container at full size until the content has finished animating
        // out, then shrink it back to the edge hotspot.
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.exitDuration) { [weak self] in
            guard let self, self.selectedProviderID == nil else { return }
            if !self.notchVisible { self.positionNotch() }
            self.popoutPanel?.orderOut(nil)
        }
    }

    /// How long the SwiftUI exit transitions run, before a panel may be torn down.
    static let exitDuration: TimeInterval = 0.2

    /// Takes back a request-for-input notice whose session has moved on. The notice
    /// is worth showing while the session is still stopped; once it is working again
    /// the notice is about nothing, and leaving it up for the rest of its time is how
    /// a brief misreading turns into a lasting wrong impression.
    private func withdrawStaleWaits(in sessions: [AgentSession]) {
        let waiting = Set(sessions.filter { $0.state == .waiting }.map(\.id))
        completionQueue.removeAll { $0.kind == .waiting && !waiting.contains($0.session.id) }
        guard let showing = completionNotice, showing.kind == .waiting, !waiting.contains(showing.session.id) else { return }
        dismissCompletion()
    }

    private func enqueueCompletions(_ notices: [CompletionNotice]) {
        let existing = Set(completionQueue.map(\.id) + [completionNotice?.id].compactMap { $0 })
        completionQueue.append(contentsOf: notices.filter { !existing.contains($0.id) })
        showNextCompletionIfNeeded()
    }

    private func showNextCompletionIfNeeded() {
        guard completionNotice == nil, !completionQueue.isEmpty else { return }
        completionNotice = completionQueue.removeFirst()
        positionCompletion()
        completionPanel?.orderFrontRegardless()
        if settings.notices.sound { NSSound(named: completionNotice?.kind == .waiting ? "Tink" : "Glass")?.play() }
        completionDismissTask?.cancel()
        // A request for input is worth more of the screen's time than a finish.
        let seconds = completionNotice?.kind == .waiting ? settings.notices.waitingSeconds : settings.notices.finishedSeconds
        completionDismissTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.dismissCompletion()
        }
    }

    private func dismissCompletion() {
        completionDismissTask?.cancel()
        completionNotice = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.exitDuration) { [weak self] in
            self?.completionPanel?.orderOut(nil)
            self?.showNextCompletionIfNeeded()
        }
    }

    /// First launch on an edge: slide the notch out and point at it, since a notch
    /// hidden at its edge gives no sign that the app opened. In the menu bar the
    /// items are their own sign, so the callout is skipped and recorded as seen.
    private func showWelcomeIfNeeded() {
        guard !settings.welcomeShown, !welcomeVisible else { return }
        if isMenuBar {
            markWelcomeShown()
            return
        }
        revealNotch()
        welcomeVisible = true
        positionWelcome()
        welcomePanel?.orderFrontRegardless()
    }

    private func dismissWelcome() {
        guard welcomeVisible else { return }
        welcomeVisible = false
        markWelcomeShown()
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.exitDuration) { [weak self] in
            self?.welcomePanel?.orderOut(nil)
        }
        scheduleDismissal()
    }

    private func markWelcomeShown() {
        settingsModel.settings.welcomeShown = true
        appliedSettings.welcomeShown = true
    }

    private func hostingView<Content: View>(_ root: Content) -> FirstMouseHostingView<Content> {
        let view = FirstMouseHostingView(rootView: root)
        view.onRightClick = { [weak self] event, host in self?.presentControls(for: event, in: host) }
        return view
    }

    private func makePanel(size: NSSize) -> NSPanel {
        let panel = PlacedPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .statusBar
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.collectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        return panel
    }

    private var screen: NSScreen? { notchPanel?.screen ?? NSScreen.main }

    /// The display a menu bar anchor is on. Status items live on the active display's
    /// menu bar, which need not be the one the hidden notch panel remembers.
    private func screen(containing rect: NSRect?) -> NSScreen? {
        guard let rect else { return screen }
        return NSScreen.screens.first { $0.frame.intersects(rect) } ?? screen
    }

    /// Where the notch's vertical centre sits: `verticalPosition` 0 is the top of the
    /// visible screen, 1 the bottom. The centre is placed first and only then kept on
    /// screen, so a change of height (a wider Dock, another provider) does not move a
    /// notch that is not at the extremes. Mapping the edges to the screen edges
    /// instead made every resize slide the notch.
    private func notchCenterY(in visible: NSRect) -> CGFloat {
        let half = notchSize.height / 2
        let center = visible.maxY - visible.height * CGFloat(settings.notch.verticalPosition)
        return min(max(center, visible.minY + half), visible.maxY - half)
    }

    /// Where the top-edge bar hangs from. The screen's own top on a display with a
    /// notch, so the bar grows out of it; the bottom of the menu bar elsewhere, where
    /// covering the menu bar would buy nothing.
    private func topEdge(of screen: NSScreen) -> CGFloat {
        hardwareNotch == nil ? screen.visibleFrame.maxY : screen.frame.maxY
    }

    private func positionNotch() {
        guard let notchPanel, let screen, placement.isEdge else { return }
        let visible = screen.visibleFrame
        // Read on every placement, not cached: the panel can move to a display with
        // a different top, and the geometry is a few property reads.
        let notch = isTop ? screen.hardwareNotch : nil
        if hardwareNotch != notch { hardwareNotch = notch }
        let size = notchVisible ? notchSize : hiddenNotchSize
        let frame: NSRect
        if isTop {
            frame = NSRect(x: (screen.frame.midX - size.width / 2).rounded(), y: topEdge(of: screen) - size.height, width: size.width, height: size.height)
        } else {
            frame = NSRect(
                x: placement == .right ? visible.maxX - size.width : visible.minX,
                y: notchCenterY(in: visible) - size.height / 2,
                width: size.width,
                height: size.height
            )
        }
        set(notchPanel, frame: frame)
    }

    /// The screen point a ring's centre sits at on the top-edge bar, whether or not
    /// the bar is showing, so cards and notices anchor to the same spot either way.
    private func topRingCenter(index: Int, on screen: NSScreen) -> CGPoint {
        let left = (screen.frame.midX - topLength / 2).rounded()
        return CGPoint(
            x: left + NotchMetrics.gaugeCenterX(index: index, count: providers.count, length: topLength),
            y: topEdge(of: screen) - topDepth
        )
    }

    private func positionPopout(for providerID: String) {
        guard let popoutPanel else { return }
        let itemFrame = isMenuBar ? statusItems.buttonFrame(for: providerID) : nil
        guard let screen = screen(containing: itemFrame) else { return }
        let visible = screen.visibleFrame
        let size = popoutSize(for: providerID)
        let target: NSRect
        if isMenuBar {
            // Below the item, centred on it, kept on screen; the tail follows the item.
            let anchor = itemFrame ?? NSRect(x: visible.maxX - 40, y: visible.maxY, width: 24, height: 22)
            let x = min(max(anchor.midX - size.width / 2, visible.minX + 8), visible.maxX - size.width - 8)
            let y = min(anchor.minY, visible.maxY) - size.height - 2
            popoutTailRatio = min(max((anchor.midX - x) / size.width, 0), 1)
            target = NSRect(x: x, y: y, width: size.width, height: size.height)
        } else if isTop {
            // Below the bar, centred on the ring, kept on screen; the tail points up at it.
            let index = providers.firstIndex { $0.id == providerID } ?? 0
            let anchor = topRingCenter(index: index, on: screen)
            let x = min(max(anchor.x - size.width / 2, visible.minX + 8), visible.maxX - size.width - 8)
            popoutTailRatio = min(max((anchor.x - x) / size.width, 0), 1)
            target = NSRect(x: x, y: anchor.y - 2 - size.height, width: size.width, height: size.height)
        } else {
            let index = providers.firstIndex { $0.id == providerID } ?? 0
            // Anchor from the screen rather than the notch panel's frame, which changes
            // as it is revealed.
            let notchTop = notchCenterY(in: visible) + notchSize.height / 2
            let anchorY = notchTop - NotchMetrics.gaugeCenterY(index: index)
            let y = min(max(anchorY - size.height / 2, visible.minY + 12), visible.maxY - size.height - 12)
            popoutTailRatio = min(max((y + size.height - anchorY) / size.height, 0), 1)
            let x = placement == .left ? visible.minX + NotchMetrics.width - 10 : visible.maxX - NotchMetrics.width + 10 - size.width
            target = NSRect(x: x, y: y, width: size.width, height: size.height)
        }
        // Moving between gauges is a genuine move of a window already on screen, so
        // here a short frame animation reads better than a jump. Appearing and
        // disappearing stay instant and let the content do the motion.
        if popoutPanel.isVisible, popoutPanel.frame != target {
            popoutIsSwitching = true
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.2
                context.timingFunction = CAMediaTimingFunction(controlPoints: 0.3, 0.7, 0, 1)
                popoutPanel.animator().setFrame(target, display: true)
            } completionHandler: {
                Task { @MainActor [weak self] in self?.popoutIsSwitching = false }
            }
        } else {
            set(popoutPanel, frame: target)
        }
    }

    private func popoutSize(for providerID: String) -> NSSize {
        let size = PopoutMetrics.frame(for: providerID, in: snapshot, tail: tail)
        return NSSize(width: size.width, height: size.height)
    }

    /// Places the notice clear of whatever the overlay is showing on this edge, once,
    /// as it appears. It is deliberately never moved again: a target that moves
    /// while it is being aimed at is worse than one that briefly overlaps.
    private func positionCompletion() {
        guard let completionPanel, let notice = completionNotice else { return }
        let itemFrame = isMenuBar ? (statusItems.buttonFrame(for: notice.session.providerID) ?? statusItems.firstButtonFrame) : nil
        guard let screen = screen(containing: itemFrame) else { return }
        let visible = screen.visibleFrame
        let size = ToastMetrics.size(tail: tail)
        if isMenuBar {
            // Under the provider's own item, so the notice names its source by position.
            let anchor = itemFrame ?? NSRect(x: visible.maxX - 40, y: visible.maxY, width: 24, height: 22)
            let x = min(max(anchor.midX - size.width / 2, visible.minX + 8), visible.maxX - size.width - 8)
            toastTailRatio = min(max((anchor.midX - x) / size.width, 0), 1)
            set(completionPanel, frame: NSRect(x: x, y: min(anchor.minY, visible.maxY) - size.height - 2, width: size.width, height: size.height))
            return
        }
        if isTop {
            // Under the provider's ring on the bar, clear of an open card, tail up.
            let index = providers.firstIndex { $0.id == notice.session.providerID } ?? 0
            let anchor = topRingCenter(index: index, on: screen)
            var top = anchor.y - 2
            if let popoutPanel, popoutPanel.isVisible { top = min(top, popoutPanel.frame.minY - Self.completionGap) }
            let x = min(max(anchor.x - size.width / 2, visible.minX + 8), visible.maxX - size.width - 8)
            toastTailRatio = min(max((anchor.x - x) / size.width, 0), 1)
            set(completionPanel, frame: NSRect(x: x, y: max(top - size.height, visible.minY + 10), width: size.width, height: size.height))
            return
        }
        let x: CGFloat
        if placement == .left {
            var leading = visible.minX + 10
            if let notchPanel, notchPanel.isVisible, notchVisible { leading = max(leading, notchPanel.frame.maxX + Self.completionGap) }
            if let popoutPanel, popoutPanel.isVisible { leading = max(leading, popoutPanel.frame.maxX + Self.completionGap) }
            x = min(leading, visible.maxX - size.width - 10)
        } else {
            var trailing = visible.maxX - 10
            if let notchPanel, notchPanel.isVisible, notchVisible { trailing = min(trailing, notchPanel.frame.minX - Self.completionGap) }
            if let popoutPanel, popoutPanel.isVisible { trailing = min(trailing, popoutPanel.frame.minX - Self.completionGap) }
            x = max(trailing - size.width, visible.minX + 10)
        }
        set(completionPanel, frame: NSRect(x: x, y: notchCenterY(in: visible) - size.height / 2, width: size.width, height: size.height))
    }

    /// Beside the revealed notch, tail toward it, centred on its height; below the
    /// bar on the top edge, tail up.
    private func positionWelcome() {
        guard let welcomePanel, let notchPanel, let screen, placement.isEdge else { return }
        let visible = screen.visibleFrame
        let size = WelcomeMetrics.size(tail: tail)
        if isTop {
            let x = min(max(screen.frame.midX - size.width / 2, visible.minX + 10), visible.maxX - size.width - 10)
            set(welcomePanel, frame: NSRect(x: x, y: topEdge(of: screen) - topDepth - Self.completionGap - size.height, width: size.width, height: size.height))
            return
        }
        let x = placement == .left
            ? min(notchPanel.frame.maxX + Self.completionGap, visible.maxX - size.width - 10)
            : max(notchPanel.frame.minX - Self.completionGap - size.width, visible.minX + 10)
        let y = min(max(notchCenterY(in: visible) - size.height / 2, visible.minY + 10), visible.maxY - size.height - 10)
        set(welcomePanel, frame: NSRect(x: x, y: y, width: size.width, height: size.height))
    }

    private static let completionGap: CGFloat = 10

    /// Frames are set instantly, never animated. Animating an `NSPanel` frame drives
    /// a window-server resize every frame. The panel is a container: it jumps to its
    /// final geometry, and all motion happens inside it in SwiftUI.
    private func set(_ panel: NSPanel, frame: NSRect) {
        panel.setFrame(frame, display: true)
    }
}

/// A panel that sits exactly where the controller puts it. AppKit's default
/// constraint keeps a window's top below the menu bar, which is right for a
/// document window and wrong for the top-edge bar: measured on a notched display,
/// a frame set at the screen's own top landed 34 points lower, under the menu bar,
/// so the bar sat beneath the hardware notch instead of growing out of it. Every
/// panel this makes is placed to the point and never dragged, so nothing is lost
/// by trusting the frame as given.
final class PlacedPanel: NSPanel {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

/// A hosting view whose window can be dragged from one declared region.
@MainActor
protocol WindowDragRegionHosting: AnyObject {
    var dragRegion: CGRect? { get set }
}

final class FirstMouseHostingView<Content: View>: NSHostingView<Content>, WindowDragRegionHosting {
    var onRightClick: ((NSEvent, NSView) -> Void)?
    /// In this view's own coordinates, matching SwiftUI's `.global` space.
    var dragRegion: CGRect?
    /// Fired for a press anywhere in the panel. Set only where the whole panel is a
    /// single target, so the panel itself can answer instead of SwiftUI.
    var onPress: (() -> Void)?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        // Intercepted here rather than in a child view: the hosting view is the only
        // NSView in the panel, so this is where AppKit delivers every click. Handing
        // the gesture to `performDrag` lets the window server track the pointer.
        if let dragRegion {
            var point = convert(event.locationInWindow, from: nil)
            if !isFlipped { point.y = bounds.height - point.y }
            if dragRegion.contains(point) {
                window?.performDrag(with: event)
                return
            }
        }
        if let onPress {
            onPress()
            return
        }
        super.mouseDown(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        guard let onRightClick else {
            super.rightMouseDown(with: event)
            return
        }
        onRightClick(event, self)
    }
}

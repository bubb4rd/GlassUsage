import AppKit
import Observation
import SwiftUI

/// Owns the menu bar item and the glass panel that drops down from it.
/// Click toggles the panel; with "Open on hover" it also opens on hover. However it opened and whatever it shows,
/// the panel closes shortly after the pointer moves away from it and the icon.
final class StatusItemController: NSObject {
    private let store: UsageStore
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let panel: GlassPanel
    private let panelModel = PanelModel()

    private var outsideClickMonitor: Any?
    private var keyMonitor: Any?
    private var hoverTracker: HoverTracker?
    private var hoverOpenTask: Task<Void, Never>?
    private var deferredRefreshTask: Task<Void, Never>?
    private var leaveWatch: Timer?
    private var statusRefreshTimer: Timer?
    private var notificationTokens: [NSObjectProtocol] = []
    private weak var observedStatusWindow: NSWindow?
    private var pointerLeftAt: CFTimeInterval?
    /// The countdown starts only once the pointer has been near the panel, so a panel opened without it
    /// (VoiceOver, keyboard, "Settings…" from the menu) doesn't close before the pointer gets there.
    private var pointerHasBeenNear = false
    /// Opened by hover and not clicked since: a click on the icon then keeps it open instead of closing it,
    /// since it was most likely aimed at opening it.
    private var openedByHover = false
    private var anchor = NSPoint.zero
    private var lastRenderedIcons: [ResolvedIcon]?
    private var lastRenderedDescription: [String] = []

    private let updater: Updater

    init(store: UsageStore, updater: Updater) {
        self.store = store
        self.updater = updater
        panel = GlassPanel()
        super.init()

        let root = UsagePanelView(store: store, updater: updater, model: panelModel,
                                  onSizeChange: { [weak self] size in
                                      // Resizing the window inside SwiftUI's layout pass is ignored; do it next turn.
                                      DispatchQueue.main.async { self?.layoutPanel(size: size) }
                                  },
                                  onQuit: { NSApp.terminate(nil) })
        panel.setContent(root)
        updater.willShowWindow = { [weak self] in self?.hidePanel() }

        if let button = statusItem.button {
            button.target = self
            button.action = #selector(statusItemClicked)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            // The percentages are drawn into the image, beside their icons.
            button.imagePosition = .imageOnly
            let tracker = HoverTracker(
                onEnter: { [weak self] in self?.pointerEnteredStatusItem() },
                onExit: { [weak self] in self?.hoverOpenTask?.cancel() })
            button.addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                                  owner: tracker, userInfo: nil))
            hoverTracker = tracker
        }
        observeStore()
        // Track screen configuration changes and status-window geometry so the overflow warning and max panel height stay current.
        notificationTokens.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.checkItemFits()
                self?.updateMaxContentHeight()
            }
        })
        attachStatusWindowObserversIfNeeded()
    }

    func shutdown() {
        hoverOpenTask?.cancel()
        deferredRefreshTask?.cancel()
        stopLeaveWatch()
        statusRefreshTimer?.invalidate()
        statusRefreshTimer = nil
        removeMonitors()
        for token in notificationTokens {
            NotificationCenter.default.removeObserver(token)
        }
        notificationTokens.removeAll()
    }

    func showPanelFromExternalTrigger() {
        if panel.isPresented {
            panel.makeKey()
        } else {
            showPanel(byHover: false)
        }
    }

    private func attachStatusWindowObserversIfNeeded() {
        guard let window = statusItem.button?.window, observedStatusWindow !== window else { return }
        observedStatusWindow = window
        // macOS drops status items that don't fit beside the notch without telling the app; Settings warns instead.
        for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didMoveNotification] {
            notificationTokens.append(NotificationCenter.default.addObserver(
                forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.checkItemFits() }
            })
        }
    }

    // MARK: Menu bar button

    private func observeStore() {
        withObservationTracking {
            updateButton()
        } onChange: {
            Task { @MainActor [weak self] in self?.observeStore() }
        }
    }

    private func updateButton(now: Date = .now) {
        guard let button = statusItem.button else { return }
        attachStatusWindowObserversIfNeeded()
        let icons = store.menuBarIcons(now: now)
        if icons != lastRenderedIcons {
            lastRenderedIcons = icons
            let description = StatusIcon.description(icons)
            lastRenderedDescription = description
            button.image = StatusIcon.image(icons)
            button.setAccessibilityLabel("GlassUsage: " + description.joined(separator: "; "))
            // The menu bar lays the item out after its image changes.
            DispatchQueue.main.async { [weak self] in self?.checkItemFits() }
        }
        let nextTooltip = panel.isPresented ? nil : lastRenderedDescription.joined(separator: "\n")
        if button.toolTip != nextTooltip {
            button.toolTip = nextTooltip
        }
        scheduleNextStatusRefresh(for: icons, now: now)
    }

    /// Fires a single lightweight wall-clock timer at the earliest upcoming window reset or 30-minute staleness
    /// boundary so menu bar rings zero out on reset and dim when stale even when offline.
    private func scheduleNextStatusRefresh(for icons: [ResolvedIcon], now: Date) {
        statusRefreshTimer?.invalidate()
        statusRefreshTimer = nil
        var earliest: Date?
        for ring in icons.flatMap(\.rings) {
            if let reset = ring.window?.resetsAt, reset > now {
                earliest = earliest.map { min($0, reset) } ?? reset
            }
            if !ring.dimmed,
               let accountID = ring.source.accountID ?? store.settings.accounts(for: ring.source.provider).first?.id,
               let fetchedAt = store.states[accountID]?.snapshot?.fetchedAt {
                let staleAt = fetchedAt.addingTimeInterval(StatusIcon.staleAfter)
                if staleAt > now {
                    earliest = earliest.map { min($0, staleAt) } ?? staleAt
                }
            }
        }
        guard let earliest else { return }
        let delay = max(1, earliest.timeIntervalSince(now) + 1)
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateButton(now: .now) }
        }
        timer.tolerance = min(5, delay * 0.1)
        RunLoop.main.add(timer, forMode: .common)
        statusRefreshTimer = timer
    }

    /// Whether macOS shows the item: one that doesn't fit is either not drawn or left under the notch.
    private func checkItemFits() {
        guard let window = statusItem.button?.window else { return }
        var hidden = !window.occlusionState.contains(.visible)
        if !hidden, let right = window.screen?.auxiliaryTopRightArea {
            hidden = window.frame.minX < right.minX
        }
        if panelModel.menuBarItemHidden != hidden { panelModel.menuBarItemHidden = hidden }
    }

    @objc private func statusItemClicked() {
        if let event = NSApp.currentEvent,
           event.type == .rightMouseUp || event.modifierFlags.contains(.control) {
            showContextMenu()
            return
        }
        hoverOpenTask?.cancel()
        if panel.isPresented {
            if openedByHover {
                openedByHover = false
                panel.makeKey()
            } else {
                hidePanel()
            }
        } else {
            showPanel(byHover: false)
        }
    }

    private func showContextMenu() {
        hoverOpenTask?.cancel()
        hidePanel()
        let menu = NSMenu()
        menu.addItem(withTitle: "Refresh Now", action: #selector(refreshNow), keyEquivalent: "r").target = self
        menu.addItem(withTitle: "Settings…", action: #selector(openSettings), keyEquivalent: ",").target = self
        if updater.isAvailable {
            menu.addItem(withTitle: "Check for Updates…", action: #selector(checkForUpdates), keyEquivalent: "").target = self
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit GlassUsage", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    @objc private func refreshNow() { Task { await store.refresh(force: true) } }

    @objc private func checkForUpdates() { updater.checkForUpdates() }

    @objc private func openSettings() {
        showPanel(byHover: false, settings: true)
    }

    // MARK: Hover

    private func pointerEnteredStatusItem() {
        guard store.settings.openOnHover, !panel.isPresented else { return }
        hoverOpenTask?.cancel()
        hoverOpenTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled else { return }
            self?.showPanel(byHover: true)
        }
    }

    // MARK: Leaving

    /// Room around the panel and icon the pointer can stray into, on top of the panel's transparent shadow insets.
    private static let leaveMargin: CGFloat = 10
    /// How long the pointer has to stay away before the panel closes, so a slip past the edge doesn't.
    private static let leaveGrace: CFTimeInterval = 0.3

    /// Polls rather than tracking areas so a panel resizing under a still pointer counts too. The timer runs only in
    /// the default run loop mode, so it waits while a menu from the panel is open or a control is being clicked.
    private func startLeaveWatch() {
        stopLeaveWatch()
        pointerLeftAt = nil
        pointerHasBeenNear = false
        let timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkPointer() }
        }
        timer.tolerance = 0.02
        leaveWatch = timer
    }

    private func checkPointer() {
        guard panel.isPresented else { return stopLeaveWatch() }
        // A held button is a drag (or a click) in progress; closing mid-drag would drop it.
        // While a folder picker sheet/panel is open or the user is typing in a TextField, keep GlassPanel alive.
        if panelModel.isModalOpen || panel.firstResponder is NSTextView || pointerIsNearPanel() || NSEvent.pressedMouseButtons != 0 {
            pointerHasBeenNear = true
            pointerLeftAt = nil
        } else if !pointerHasBeenNear {
            return
        } else if let left = pointerLeftAt {
            if CACurrentMediaTime() - left >= Self.leaveGrace { hidePanel() }
        } else {
            pointerLeftAt = CACurrentMediaTime()
        }
    }

    /// Over the panel, the icon, the gap between them, or a window the panel opened (the Privacy popover hangs
    /// off it in a window of its own). Such a window sits at the panel's level or above to show over it, which
    /// leaves out normal windows like Sparkle's.
    private func pointerIsNearPanel() -> Bool {
        let pointer = NSEvent.mouseLocation
        let margin = Self.leaveMargin
        let buttonRect = statusButtonScreenRect()
        let baseRect = buttonRect.isEmpty ? panel.frame : panel.frame.union(buttonRect)
        if baseRect.insetBy(dx: -margin, dy: -margin).contains(pointer) { return true }
        return NSApp.windows.contains {
            $0.isVisible && $0.level >= panel.level && $0.frame.insetBy(dx: -margin, dy: -margin).contains(pointer)
        }
    }

    private func stopLeaveWatch() {
        leaveWatch?.invalidate()
        leaveWatch = nil
    }

    // MARK: Panel

    private func statusButtonScreenRect() -> NSRect {
        guard let button = statusItem.button, let window = button.window else { return .zero }
        return window.convertToScreen(button.convert(button.bounds, to: nil))
    }

    private func updateMaxContentHeight() {
        let screen = statusItem.button?.window?.screen ?? NSScreen.main
        guard let visible = screen?.visibleFrame, visible.height > 0 else { return }
        let next = max(visible.height - 24, 280)
        if abs(panelModel.maxContentHeight - next) > 1 {
            panelModel.maxContentHeight = next
        }
    }

    /// `settings` opens on Settings, otherwise on the usage page: a panel reopened mid-fade skips the close's
    /// reset and would otherwise come back on whatever page it closed on.
    private func showPanel(byHover: Bool, settings: Bool = false) {
        updateMaxContentHeight()
        let buttonRect = statusButtonScreenRect()
        if !buttonRect.isEmpty {
            anchor = NSPoint(x: buttonRect.midX, y: buttonRect.minY - 6)
        } else if let visible = NSScreen.main?.visibleFrame {
            anchor = NSPoint(x: visible.maxX - 200, y: visible.maxY - 6)
        }
        openedByHover = byHover
        panelModel.showingSettings = settings
        layoutPanel(size: panel.idealContentSize())

        // Hover can open it mid-typing; keystrokes stay with the app being typed in until a click on the panel or icon.
        panel.present(takeFocus: !byHover)
        panelModel.revealed = true
        statusItem.button?.highlight(true)
        statusItem.button?.toolTip = nil

        // Defer stale refreshes until after the 0.36s unroll finishes so Frame 1 has zero main-thread/IO contention.
        deferredRefreshTask?.cancel()
        deferredRefreshTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(380))
            guard !Task.isCancelled else { return }
            self?.store.refreshIfStale()
        }

        startLeaveWatch()
        removeMonitors()
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.panelModel.isModalOpen else { return }
                self.hidePanel()
            }
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown]) { [weak self] event in
            guard let self else { return event }
            if event.type == .leftMouseDown, event.window === self.panel {
                self.openedByHover = false
                self.panel.makeKey()
            }
            guard event.type == .keyDown, !self.panelModel.isModalOpen else { return event }
            if event.keyCode == 53 { // Escape: leave TextField or popover first, then Settings, then close.
                if self.panel.firstResponder is NSTextView { return event }
                if self.panel.childWindows?.contains(where: \.isVisible) == true { return event }
                if self.panelModel.showingSettings { self.panelModel.showingSettings = false } else { self.hidePanel() }
                return nil
            }
            let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            guard modifiers == .command else { return event }
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "r": Task { await self.store.refresh(force: true) }
            case ",": self.panelModel.showingSettings.toggle()
            case "q": NSApp.terminate(nil)
            default: return event
            }
            return nil
        }
    }

    private func hidePanel() {
        deferredRefreshTask?.cancel()
        deferredRefreshTask = nil
        guard panel.isPresented else { return }
        panelModel.revealed = false
        stopLeaveWatch()
        openedByHover = false
        removeMonitors()
        statusItem.button?.highlight(false)
        panel.dismiss { [weak self] in
            self?.panelModel.showingSettings = false
            self?.updateButton()
        }
    }

    private func removeMonitors() {
        if let outsideClickMonitor { NSEvent.removeMonitor(outsideClickMonitor) }
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        outsideClickMonitor = nil
        keyMonitor = nil
    }

    /// Keeps the panel hanging from the status item as its content grows or shrinks.
    private func layoutPanel(size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        panel.contentSizeHint = size
        let buttonRect = statusButtonScreenRect()
        if !buttonRect.isEmpty {
            anchor = NSPoint(x: buttonRect.midX, y: buttonRect.minY - 6)
        }
        let screen = statusItem.button?.window?.screen ?? NSScreen.main
        panel.place(contentSize: size, centerX: anchor.x, top: anchor.y, within: screen?.visibleFrame ?? .zero,
                    animated: panel.isVisible)
    }
}

@Observable
final class PanelModel {
    var showingSettings = false
    /// Drives the content's entrance as the panel opens and its exit as it closes.
    var revealed = false
    var range: SpendRange = .today
    var breakdown: SpendBreakdown = .models
    /// macOS isn't showing the menu bar item: the menu bar is too full beside the notch.
    var menuBarItemHidden = false
    /// True while Settings is presenting an `NSOpenPanel` so the panel doesn't auto-dismiss behind it.
    var isModalOpen = false
    /// Maximum height the panel content may occupy on the current display before scrolling vertically.
    var maxContentHeight: CGFloat = 760
}

private final class HoverTracker: NSResponder {
    private let onEnter: () -> Void
    private let onExit: () -> Void

    init(onEnter: @escaping () -> Void, onExit: @escaping () -> Void) {
        self.onEnter = onEnter
        self.onExit = onExit
        super.init()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func mouseEntered(with event: NSEvent) { onEnter() }
    override func mouseExited(with event: NSEvent) { onExit() }
}

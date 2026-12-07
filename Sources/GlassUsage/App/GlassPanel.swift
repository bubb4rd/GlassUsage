import AppKit
import SwiftUI

/// Borderless, non-activating Liquid Glass panel. It takes key focus (for Escape and
/// keyboard navigation) without activating the app or stealing focus from the frontmost app.
final class GlassPanel: NSPanel {
    static let cornerRadius: CGFloat = 26
    /// Transparent room around the glass so its own shadow isn't clipped by the window rect.
    /// Kept small on top so the window never overlaps the menu bar item.
    static let shadowInsets = NSEdgeInsets(top: 4, left: 24, bottom: 32, right: 24)

    var contentSizeHint = CGSize(width: 360, height: 420)
    /// Open, or opening; false as soon as it starts closing, so a click mid-fade reopens it.
    private(set) var isPresented = false
    private let glass = NSGlassEffectView()
    private let clipView = NSView()
    private var hostingView: NSView?
    /// Where `place` last put the window, which opening unrolls to even mid-resize.
    private var restingFrame = NSRect.zero
    /// Bumped on every open, so a close that's still fading out doesn't hide a panel reopened meanwhile.
    private var presentation = 0
    private let cursorTracker = CursorTracker()

    init() {
        super.init(contentRect: NSRect(origin: .zero, size: contentSizeHint),
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: true)
        isFloatingPanel = true
        level = .statusBar
        isOpaque = false
        backgroundColor = .clear
        // The window server's shadow traces the rectangular frame, not the rounded glass,
        // leaving a hairline box around the panel; the glass draws its own edge and depth.
        hasShadow = false
        hidesOnDeactivate = false
        isMovable = false
        isReleasedWhenClosed = false
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]

        glass.cornerRadius = Self.cornerRadius
        glass.style = .regular
        glass.wantsLayer = true
        let container = NSView()
        container.wantsLayer = true
        container.frame = NSRect(origin: .zero, size: contentSizeHint)
        glass.frame = restingGlassFrame(for: container.bounds.size)
        glass.autoresizingMask = []
        container.addSubview(glass)

        clipView.frame = glass.bounds
        clipView.autoresizingMask = [.width, .height]
        clipView.clipsToBounds = true
        glass.contentView = clipView

        glass.addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                                             owner: cursorTracker))
        PanelCursor.allowSettingInBackground()
        contentView = container
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// Height changes (spend on/off, range, Settings) animate the window and the SwiftUI content together.
    static let resizeDuration: TimeInterval = 0.25

    func setContent<Content: View>(_ view: Content) {
        // Pinned to the top of `clipView` at resting height, so unrolling or folding `glass` reveals
        // or hides the bottom edge via GPU clipping without forcing SwiftUI layout passes on every frame.
        let hosting = NSHostingView(rootView: view.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top))
        hosting.sizingOptions = []
        hosting.frame = clipView.bounds
        hosting.autoresizingMask = [.width, .minYMargin]
        clipView.subviews.forEach { $0.removeFromSuperview() }
        clipView.addSubview(hosting)
        hostingView = hosting
    }

    /// SwiftUI's ideal size for the current content, before the panel has been laid out.
    func idealContentSize() -> CGSize {
        guard let size = hostingView?.fittingSize, size.width > 0, size.height > 0 else { return contentSizeHint }
        return size
    }

    /// Sizes the window around `contentSize` with the glass's top edge at `top`, centered on `centerX`,
    /// kept inside `bounds`. `animated` grows or shrinks it from the top edge.
    func place(contentSize: CGSize, centerX: CGFloat, top: CGFloat, within bounds: NSRect, animated: Bool) {
        let insets = Self.shadowInsets
        let clampedHeight: CGFloat
        var glassX = centerX - contentSize.width / 2
        var glassY: CGFloat
        if bounds.width > 0 && bounds.height > 0 {
            clampedHeight = min(contentSize.height, max(bounds.height - 16, 200))
            let minX = bounds.minX + 8
            let maxX = max(minX, bounds.maxX - contentSize.width - 8)
            glassX = min(max(glassX, minX), maxX)
            glassY = max(bounds.minY + 8, top - clampedHeight)
        } else {
            clampedHeight = contentSize.height
            glassY = top - clampedHeight
        }
        let frame = NSRect(x: glassX - insets.left, y: glassY - insets.bottom,
                           width: contentSize.width + insets.left + insets.right,
                           height: clampedHeight + insets.top + insets.bottom)
        // Skip duplicate size reports (e.g. from SwiftUI during the open unroll) so they don't
        // stomp the in-flight presentation animation.
        guard frame != restingFrame else { return }
        restingFrame = frame
        let targetGlass = restingGlassFrame(for: frame.size)
        let shouldAnimate = animated && frame != self.frame && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        guard shouldAnimate else {
            setFrame(frame, display: true)
            glass.frame = targetGlass
            syncHostingFrame(for: targetGlass.size)
            return
        }
        // Lay out SwiftUI once at the target size (top-pinned) before animating the window and glass frames.
        syncHostingFrame(for: targetGlass.size)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.resizeDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            context.allowsImplicitAnimation = true
            animator().setFrame(frame, display: false)
            glass.animator().frame = targetGlass
        }
    }

    /// Opening drops the panel from the menu bar: it fades in while `NSGlassEffectView` unrolls inside the
    /// fixed-frame window from a shorter height, its top edge pinned (avoiding per-frame window backing-store
    /// resizes and SwiftUI relayouts). Closing folds it back up as it fades. Reduce Motion keeps only the fades.
    func present(takeFocus: Bool) {
        isPresented = true
        cursorTracker.isActive = true
        presentation += 1
        let motion = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let targetGlass = restingGlassFrame(for: restingFrame.size)
        if frame != restingFrame { setFrame(restingFrame, display: false) }
        if !isVisible {
            alphaValue = 0
            glass.frame = motion ? foldedGlassFrame(for: restingFrame.size) : targetGlass
            syncHostingFrame(for: targetGlass.size)
        }
        orderFrontRegardless()
        if takeFocus { makeKey() }
        NSAnimationContext.runAnimationGroup { context in
            // Gentle enough at the start that the unroll still shows while the fade comes up.
            context.duration = 0.36
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.3, 0.75, 0.25, 1)
            context.allowsImplicitAnimation = true
            animator().alphaValue = 1
            glass.animator().frame = targetGlass
        }
    }

    func dismiss(completion: @escaping @MainActor () -> Void) {
        isPresented = false
        cursorTracker.isActive = false
        cursorTracker.stop()
        PanelCursor.reset()
        let shown = presentation
        let motion = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let foldedGlass = foldedGlassFrame(for: restingFrame.size)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            context.allowsImplicitAnimation = true
            animator().alphaValue = 0
            if motion { glass.animator().frame = foldedGlass }
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.presentation == shown else { return }
                self.orderOut(nil)
                self.glass.frame = self.restingGlassFrame(for: self.restingFrame.size)
                completion()
            }
        }
    }

    private func restingGlassFrame(for windowSize: CGSize) -> NSRect {
        let insets = Self.shadowInsets
        return NSRect(x: insets.left, y: insets.bottom,
                      width: max(windowSize.width - insets.left - insets.right, 0),
                      height: max(windowSize.height - insets.top - insets.bottom, 0))
    }

    /// `restingGlassFrame` with its bottom raised by a tenth of its height, top edge in place.
    private func foldedGlassFrame(for windowSize: CGSize) -> NSRect {
        let full = restingGlassFrame(for: windowSize)
        let lift = (full.height * 0.1).rounded()
        return NSRect(x: full.minX, y: full.minY + lift, width: full.width, height: full.height - lift)
    }

    /// Sizes `hostingView` to the resting glass dimensions pinned to the top edge of `clipView`.
    private func syncHostingFrame(for glassSize: CGSize) {
        hostingView?.frame = NSRect(x: 0, y: clipView.bounds.height - glassSize.height,
                                    width: glassSize.width, height: glassSize.height)
    }
}

/// Hands the pointer's moves over the glass to `PanelCursor`. The app underneath answers the same moves with its
/// own cursor, often a few milliseconds after ours (a web view picks it in another process), so after each move we
/// reassert with a short 4ms burst (under half a 120Hz frame) and step down to 16ms until it settles—cutting
/// main-thread timer wakeups and WindowServer IPC by >90% compared to a continuous 1ms spin.
private final class CursorTracker: NSResponder {
    private static let fastPhase: CFTimeInterval = 0.04
    private static let settle: CFTimeInterval = 0.20
    private static let fastInterval: TimeInterval = 0.004
    private static let slowInterval: TimeInterval = 0.016

    var isActive = false
    private var timer: Timer?
    private var isFastPhase = false
    private var fastUntil: CFTimeInterval = 0
    private var holdUntil: CFTimeInterval = 0

    override func mouseEntered(with event: NSEvent) { moved() }
    override func mouseMoved(with event: NSEvent) { moved() }
    override func mouseExited(with event: NSEvent) {
        PanelCursor.pointerInside = false
        stop()
    }

    private func moved() {
        guard isActive else { return }
        PanelCursor.pointerInside = true
        let now = CACurrentMediaTime()
        fastUntil = now + Self.fastPhase
        holdUntil = now + Self.settle
        if timer == nil || !isFastPhase {
            schedule(interval: Self.fastInterval, fast: true)
        }
    }

    private func schedule(interval: TimeInterval, fast: Bool) {
        timer?.invalidate()
        isFastPhase = fast
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.reassert() }
        }
        timer.tolerance = fast ? 0.0005 : 0.002
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func reassert() {
        let now = CACurrentMediaTime()
        guard isActive, PanelCursor.pointerInside, now < holdUntil else { return stop() }
        PanelCursor.apply()
        if isFastPhase, now >= fastUntil {
            schedule(interval: Self.slowInterval, fast: false)
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        isFastPhase = false
    }
}

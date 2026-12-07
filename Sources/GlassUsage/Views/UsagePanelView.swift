import SwiftUI

/// The drop-down panel. Data first: the numbers lead and every label is small and quiet.
struct UsagePanelView: View {
    let store: UsageStore
    let updater: Updater
    @Bindable var model: PanelModel
    let onSizeChange: (CGSize) -> Void
    let onQuit: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let width: CGFloat = 360
    /// Paired with the window's own resize animation in GlassPanel.
    static let resize = Animation.easeInOut(duration: GlassPanel.resizeDuration)
    /// Height occupied by the pinned header (28pt bar + 12pt top padding).
    private static let headerHeight: CGFloat = 40

    private var maxBodyHeight: CGFloat {
        max(model.maxContentHeight - Self.headerHeight, 220)
    }

    var body: some View {
        Group {
            if model.showingSettings {
                SettingsView(store: store, updater: updater, menuBarHidden: model.menuBarItemHidden,
                             maxBodyHeight: maxBodyHeight,
                             isModalOpen: $model.isModalOpen,
                             onBack: { model.showingSettings = false }, onQuit: onQuit)
            } else {
                main
            }
        }
        .transition(.opacity)
        .environment(\.panelRevealed, model.revealed)
        .environment(\.chartFill, store.settings.chartFill)
        .frame(width: Self.width)
        .fixedSize(horizontal: false, vertical: true)
        .font(.system(size: 13))
        .animation(reduceMotion ? nil : Self.resize, value: model.showingSettings)
        .onGeometryChange(for: CGSize.self, of: \.size) { onSizeChange($0) }
    }

    private var main: some View {
        let settings = store.settings
        // In the menu bar's order, so the provider it leads with heads the panel.
        let providers = settings.panelProviders

        return TimelineView(.animation(minimumInterval: 30, paused: !model.revealed || model.showingSettings)) { context in
            let now = context.date
            VStack(alignment: .leading, spacing: 0) {
                header(now: now, providers: providers, settings: settings)
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .zIndex(2)

                AdaptiveScrollBody(maxHeight: maxBodyHeight) {
                    VStack(alignment: .leading, spacing: 0) {
                        if providers.isEmpty {
                            emptyProvidersState
                                .reveal(after: Motion.step)
                        } else {
                            LimitsSection(store: store, providers: providers, now: now) {
                                model.showingSettings = true
                            }
                            .zIndex(1)
                        }

                        if !providers.isEmpty, settings.showSpend {
                            let summary = store.spendSummary(providers: providers, range: model.range, unit: settings.spendUnit)
                            SpendSection(summary: summary, range: $model.range, breakdown: $model.breakdown,
                                         style: settings.spendView, colors: settings.spendColors, lists: settings.shownSpendLists,
                                         isLoading: store.localReports.isEmpty)
                                .environment(\.appSettings, settings)
                                // The same gap as between providers, so every block sits the same distance apart.
                                .padding(.top, 9)
                                .reveal(after: Motion.step * Double(providers.count + 1))
                                .transition(.opacity)
                                .animation(reduceMotion ? nil : Self.resize, value: model.range)
                                .animation(reduceMotion ? nil : Self.resize, value: model.breakdown)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 14)
                }
                .zIndex(1)
            }
        }
    }

    private var emptyProvidersState: some View {
        VStack(spacing: 10) {
            Text("No providers enabled.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            Button {
                model.showingSettings = true
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "gearshape").font(.system(size: 10.5, weight: .medium))
                    Text("Open Settings")
                }
                .padding(.horizontal, 10)
                .chip(selected: true)
            }
            .buttonStyle(.plain)
            .help("Choose which providers to track")
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 22)
    }

    private func header(now: Date, providers: [ProviderID], settings: AppSettings) -> some View {
        HStack(spacing: 6) {
            if let first = providers.first {
                let accounts = settings.accounts(for: first)
                let active = settings.activeAccount(for: first)
                ProviderTitle(provider: first,
                              accountLabel: accounts.count > 1 ? active.displayLabel : nil,
                              accountDetail: accounts.count > 1 ? active.sourceSummary : nil,
                              state: store.state(forAccount: active.id), now: now)
            }
            Spacer(minLength: 4)
            // Only once the reading is as old as the menu bar glyph's dimming; the spinning button covers refreshes.
            if !store.isRefreshing, store.lastRefresh.map({ now.timeIntervalSince($0) > StatusIcon.staleAfter }) ?? true {
                Text(Format.ago(store.lastRefresh, now: now))
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
                    .help(store.lastRefresh.map { "Last refreshed \(Format.clock($0, now: now))" } ?? "")
            }
            IconButton(symbol: "arrow.clockwise",
                       help: "Refresh (⌘R)" + (store.lastRefresh.map { ". Last refreshed \(Format.clock($0, now: now))" } ?? ""),
                       spinning: store.isRefreshing) {
                Task { await store.refresh(force: true) }
            }
            .disabled(store.isRefreshing)
            IconButton(symbol: "dollarsign.circle", help: settings.showSpend ? "Hide token spend" : "Show token spend",
                       active: settings.showSpend) {
                withAnimation(reduceMotion ? nil : Self.resize) { settings.showSpend.toggle() }
            }
            IconButton(symbol: "gearshape", help: updater.availableVersion == nil ? "Settings (⌘,)" : "Settings (⌘,): update available") {
                model.showingSettings = true
            }
            .overlay(alignment: .topTrailing) {
                if updater.availableVersion != nil {
                    Circle().fill(Theme.good).frame(width: 6, height: 6).offset(x: -3, y: 3)
                        .accessibilityHidden(true)
                }
            }
        }
        .frame(height: 28)
        .reveal(after: 0)
        // Above the limits below it, which the title's warning card rolls out over.
        .zIndex(1)
    }
}

/// Keeps the panel snug to its content when it fits on screen, and switches seamlessly to vertical scrolling
/// capped at `maxHeight` when content exceeds the visible display height — without resetting child view state.
struct AdaptiveScrollBody<Content: View>: View {
    let maxHeight: CGFloat
    @ViewBuilder let content: () -> Content

    @State private var contentHeight: CGFloat = 0

    var body: some View {
        let needsScroll = contentHeight > maxHeight + 1
        ScrollView(.vertical, showsIndicators: needsScroll) {
            content()
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self, of: \.size.height) { height in
                    if abs(contentHeight - height) > 0.5 {
                        contentHeight = height
                    }
                }
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollDisabled(!needsScroll)
        .scrollClipDisabled(!needsScroll)
        .frame(height: contentHeight > 0 ? min(contentHeight, maxHeight) : nil)
        .frame(maxHeight: maxHeight)
        .overlay(alignment: .top) {
            if needsScroll {
                Rectangle().fill(Theme.hair).frame(height: 0.5)
                    .accessibilityHidden(true)
            }
        }
    }
}

// MARK: Limits

struct LimitsSection: View {
    let store: UsageStore
    let providers: [ProviderID]
    let now: Date
    let onOpenSettings: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(providers.enumerated()), id: \.element) { index, provider in
                // The first provider's title sits in the panel header. Descending zIndex keeps each provider's
                // unrolled WarningCard above the providers below it.
                ProviderLimits(store: store, provider: provider, now: now, showsTitle: index > 0,
                               preferredGroup: store.settings.panelGroup(for: provider),
                               onOpenSettings: onOpenSettings)
                    .zIndex(Double(providers.count - index))
                    .reveal(after: Motion.step * Double(index + 1))
            }
        }
    }
}

private struct ProviderLimits: View {
    let store: UsageStore
    let provider: ProviderID
    let now: Date
    let showsTitle: Bool
    /// The model group chosen in Settings; nil follows the group closest to its limit.
    let preferredGroup: String?
    let onOpenSettings: () -> Void

    /// Model group the arrows stepped to; nil shows the same group as the menu bar.
    @State private var pickedGroup: String?
    @Environment(\.panelRevealed) private var revealed
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let accounts = store.settings.accounts(for: provider)
        let active = store.settings.activeAccount(for: provider)
        let otherAccounts = accounts.filter { $0.id != active.id }
        let state = store.state(forAccount: active.id)
        let snapshot = state.snapshot?.current(at: now)
        let group = snapshot?.shownGroup(preferring: pickedGroup ?? preferredGroup)

        VStack(alignment: .leading, spacing: 0) {
            if showsTitle || group != nil {
                HStack(spacing: 7) {
                    if showsTitle {
                        ProviderTitle(provider: provider,
                                      accountLabel: accounts.count > 1 ? active.displayLabel : nil,
                                      accountDetail: accounts.count > 1 ? active.sourceSummary : nil,
                                      state: state, now: now)
                    }
                    if let snapshot, let group {
                        // Labels and rings fade over together, at the picker's own pace.
                        GroupPicker(groups: snapshot.groups, selected: group) { picked in
                            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) { pickedGroup = picked }
                        }
                    }
                }
                .padding(.bottom, showsTitle ? 6 : 8)
                .zIndex(1)
            }

            if let snapshot {
                LimitRingsRow(windows: shownWindows(snapshot, group: group), accountID: active.id, now: now)
            } else if store.signingInAccountIDs.contains(active.id) {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("Waiting for sign-in…").font(.system(size: 11)).foregroundStyle(.secondary)
                }
                .padding(.top, 2)
            } else if state.error == nil {
                Text("Checking…").font(.system(size: 11)).foregroundStyle(.tertiary)
            }
            // With a reading on screen the error waits behind the title's warning glyph; without one it's all there is.
            if snapshot == nil, !store.signingInAccountIDs.contains(active.id), let error = state.error {
                let message = error.isNotConnected ? signInHint(for: active) : (error.errorDescription ?? "")
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("⚠︎ \(message)")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .help(message)
                    if error.isNotConnected {
                        Spacer(minLength: 4)
                        if active.isManaged {
                            Button("Sign in") { store.startSignIn(for: active) }
                                .buttonStyle(.plain)
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(.primary)
                                .padding(.horizontal, 7)
                                .frame(height: 20)
                                .background(RoundedRectangle(cornerRadius: 6).fill(Theme.fill2))
                                .pointingHand()
                                .fixedSize()
                        } else {
                            Button("Settings", action: onOpenSettings)
                                .buttonStyle(.plain)
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 7)
                                .frame(height: 20)
                                .background(RoundedRectangle(cornerRadius: 6).fill(Theme.fill1))
                                .pointingHand()
                                .fixedSize()
                        }
                    }
                }
                .padding(.top, 3)
            }

            // Secondary accounts collapse into compact clickable radio rows right below the active rings.
            if !otherAccounts.isEmpty {
                VStack(spacing: 4) {
                    ForEach(otherAccounts) { account in
                        AccountStripRow(account: account,
                                        state: store.state(forAccount: account.id),
                                        isSigningIn: store.signingInAccountIDs.contains(account.id),
                                        preferredGroup: preferredGroup,
                                        now: now) {
                            withAnimation(reduceMotion ? nil : UsagePanelView.resize) {
                                pickedGroup = nil
                                store.settings.setActiveAccount(account.id, for: provider)
                            }
                        }
                    }
                }
                .padding(.top, 9)
            }
        }
        .padding(.top, showsTitle ? 9 : 6)
        .padding(.bottom, 8)
        .onChange(of: revealed) { _, isRevealed in
            if !isRevealed { pickedGroup = nil }
        }
    }

    private func signInHint(for account: ProviderAccount) -> String {
        if account.isManaged { return "Not signed in to \(account.displayLabel)." }
        return provider.signInHint
    }

    /// The shown group's windows (or all of them when windows are account-wide), shortest first.
    private func shownWindows(_ snapshot: ProviderSnapshot, group: String?) -> [UsageWindow] {
        snapshot.windows.filter { $0.group == group }.sorted { $0.duration < $1.duration }
    }
}

/// One collapsed account row below a multi-account provider's rings: a status-colored radio circle, the
/// account label and plan, and its compact window percentages. Clicking swaps it into the full rings.
private struct AccountStripRow: View {
    let account: ProviderAccount
    let state: ProviderState
    let isSigningIn: Bool
    let preferredGroup: String?
    let now: Date
    let onSelect: () -> Void

    @State private var hovering = false
    @Environment(\.panelRevealed) private var revealed

    var body: some View {
        let snapshot = state.snapshot?.current(at: now)
        let group = snapshot?.shownGroup(preferring: preferredGroup)
        let windows = snapshot.map { snap in
            snap.windows.filter { $0.group == group }.sorted { $0.duration < $1.duration }
        } ?? []
        let mostConstrained = windows.max { $0.percent < $1.percent }
        let band = mostConstrained.map { Theme.Band(window: $0, now: now) }

        Button(action: onSelect) {
            HStack(spacing: 6) {
                radioIndicator(band: band, hasError: state.error != nil && snapshot == nil)
                Text(account.displayLabel)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(hovering ? .primary : .secondary)
                    .lineLimit(1)
                if let plan = snapshot?.plan {
                    Text(plan)
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                if !windows.isEmpty {
                    HStack(spacing: 5) {
                        ForEach(Array(windows.enumerated()), id: \.element.id) { index, window in
                            if index > 0 {
                                Text("·").foregroundStyle(.quaternary)
                            }
                            let isCritical = Theme.Band(percent: window.percent) == .critical
                            HStack(spacing: 2.5) {
                                Text(Format.percent(window.percent))
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundStyle(isCritical ? AnyShapeStyle(Theme.critical) : AnyShapeStyle(hovering ? .primary : .secondary))
                                Text(compactWindowLabel(window))
                                    .font(.system(size: 10))
                                    .foregroundStyle(.tertiary)
                            }
                        }
                    }
                    .monospacedDigit()
                    .fixedSize()
                } else if isSigningIn {
                    Text("Signing in…")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                } else if let error = state.error {
                    Text(error.isNotConnected ? "Not signed in" : "Unavailable")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.warning)
                } else {
                    Text("Checking…")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 26)
            .background(RoundedRectangle(cornerRadius: 8).fill(hovering ? Theme.fill2 : Theme.fill1))
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .pointingHand()
        .onHover { hovering = $0 }
        .onChange(of: revealed) { _, isRevealed in if !isRevealed { hovering = false } }
        .help(tooltip(snapshot: snapshot, windows: windows))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText(windows: windows))
        .accessibilityHint("Switch to \(account.displayLabel)")
    }

    @ViewBuilder
    private func radioIndicator(band: Theme.Band?, hasError: Bool) -> some View {
        if isSigningIn {
            ProgressView()
                .controlSize(.mini)
                .scaleEffect(0.7)
                .frame(width: 9, height: 9)
        } else if let band {
            ZStack {
                Circle()
                    .fill(band.color.opacity(hovering ? 0.45 : 0.14))
                Circle()
                    .strokeBorder(band.color, lineWidth: 1.5)
            }
            .frame(width: 9, height: 9)
        } else if hasError {
            Circle()
                .strokeBorder(Theme.warning, lineWidth: 1.5)
                .frame(width: 9, height: 9)
        } else {
            Circle()
                .strokeBorder(Color.primary.opacity(0.25), lineWidth: 1.25)
                .frame(width: 9, height: 9)
        }
    }

    private func compactWindowLabel(_ window: UsageWindow) -> String {
        switch window.key {
        case "weekly": "wk"
        case "monthly": "mo"
        default: window.shortLabel
        }
    }

    private func tooltip(snapshot: ProviderSnapshot?, windows: [UsageWindow]) -> String {
        var parts = ["Switch to \(account.displayLabel)"]
        if let email = snapshot?.accountEmail { parts.append(email) }
        else { parts.append(account.sourceSummary) }
        if !windows.isEmpty {
            let summary = windows.map { window in
                let reset = window.resetsAt.map { " (resets in \(Format.until($0, now: now)))" } ?? ""
                return "\(window.shortLabel) \(Format.percent(window.percent))\(reset)"
            }.joined(separator: " · ")
            parts.append(summary)
        } else if let err = state.error?.errorDescription {
            parts.append(err)
        }
        return parts.joined(separator: " — ")
    }

    private func accessibilityText(windows: [UsageWindow]) -> String {
        let base = "\(account.provider.displayName) \(account.displayLabel)"
        if windows.isEmpty { return base }
        let readings = windows.map { "\($0.title) \(Format.percent($0.percent))" }.joined(separator: ", ")
        return "\(base): \(readings)"
    }
}

/// Logo, name, optional account badge, plan, and a warning glyph while the reading shown is older than a failed refresh.
private struct ProviderTitle: View {
    let provider: ProviderID
    var accountLabel: String? = nil
    var accountDetail: String? = nil
    let state: ProviderState
    let now: Date

    @State private var hovering = false
    @State private var pinned = false
    @Environment(\.panelRevealed) private var revealed
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var showingWarning: Bool { hovering || pinned }

    var body: some View {
        HStack(spacing: 6) {
            ProviderLogo(provider: provider, size: 14)
            Text(provider.displayName).font(.system(size: 12.5, weight: .semibold)).fixedSize()
            if let accountLabel {
                Text(accountLabel)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .frame(height: 18)
                    .background(Capsule().fill(Theme.fill2))
                    .lineLimit(1)
                    .layoutPriority(-1)
                    .help(state.snapshot?.accountEmail ?? accountDetail ?? accountLabel)
            }
            if let plan = state.snapshot?.plan {
                Text(plan)
                    .font(.system(size: 12.5))
                    .foregroundStyle(accountLabel == nil ? .secondary : .tertiary)
                    .lineLimit(1)
                    .fixedSize()
            }
            if let error = state.error, state.snapshot != nil {
                Button {
                    pinned.toggle()
                } label: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.warning)
                        .frame(width: 18, height: 18)
                        .background(RoundedRectangle(cornerRadius: 4).fill(pinned ? Theme.fill2 : .clear))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .pointingHand()
                .onHover { hovering = $0 }
                .onDisappear {
                    hovering = false
                    pinned = false
                }
                .accessibilityLabel("Warning: \(error.errorDescription ?? "")")
                .accessibilityHint(pinned ? "Hide error details" : "Pin error details")
            }
        }
        // Rolls down over the rings from under the title, which starts at the panel's leading edge.
        .overlay(alignment: .topLeading) {
            if showingWarning, let error = state.error, let snapshot = state.snapshot {
                WarningCard(message: error.errorDescription ?? "",
                            detail: "Showing the reading from \(Format.ago(snapshot.fetchedAt, now: now)).")
                    .offset(y: 24)
                    .transition(reduceMotion ? .opacity : .scale(scale: 0.92, anchor: .top).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? .easeOut(duration: 0.12) : Motion.curve(showingWarning, Motion.enter, delay: 0), value: showingWarning)
        .onChange(of: revealed) { _, isRevealed in
            if !isRevealed {
                hovering = false
                pinned = false
            }
        }
    }
}

/// A provider's error, unrolled from its title's warning glyph.
private struct WarningCard: View {
    let message: String
    let detail: String

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(message).font(.system(size: 11.5))
            Text(detail).font(.system(size: 10.5)).foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(width: UsagePanelView.width - 32, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: 10)
                .fill(Color(nsColor: .controlBackgroundColor).opacity(0.97))
                .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
        }
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.warning.opacity(0.45), lineWidth: 0.5))
        .allowsHitTesting(false)
    }
}

/// The shown model group's name between arrows that step through the groups, flush with the trailing edge.
private struct GroupPicker: View {
    let groups: [String]
    let selected: String
    let pick: (String) -> Void

    var body: some View {
        HStack(spacing: 0) {
            Spacer(minLength: 8)
            CycleArrows(options: groups.map { ($0, $0) }, selection: selected, noun: "model group", select: pick)
        }
    }
}

/// A provider's limit rings laid out across the panel width. Two-window rows share fixed columns across every
/// provider so the second ring aligns vertically and hidden hover text never steals space from its neighbor; a
/// single-window group (Antigravity's Argon) starts at the leading edge and uses the full row.
struct LimitRingsRow: View {
    let windows: [UsageWindow]
    let accountID: String
    let now: Date

    /// Fixed split inside the 328pt row (66pt rings + 8pt label gap + 10pt between columns) so the session window
    /// gets 79pt of text and the wider weekly/monthly window gets 91pt (fitting "week ▲ near limit" on one line).
    static let columnGap: CGFloat = 10
    static let leadingColumnWidth: CGFloat = 153

    var body: some View {
        HStack(spacing: Self.columnGap) {
            ForEach(Array(windows.enumerated()), id: \.element.id) { index, window in
                // Keyed by account, group and window so switching accounts or groups fades in and sweeps cleanly.
                LimitRing(window: window, now: now, delay: 0.05 + 0.08 * Double(index))
                    .frame(width: windows.count == 2 && index == 0 ? Self.leadingColumnWidth : nil,
                           alignment: .leading)
                    .frame(maxWidth: windows.count == 2 && index == 0 ? nil : .infinity,
                           alignment: .leading)
                    .id("\(accountID)/\(window.id)")
            }
        }
    }
}

/// Session or weekly window as a ring, anchored in its raw usage band and warming along its leading tip into the
/// pace band when usage runs hot. A fainter arc ahead of the fill shows where the window ends at the current pace;
/// hovering swaps the text to that projection and deepens the tip warmth.
private struct LimitRing: View {
    let window: UsageWindow
    let now: Date
    /// After the enclosing block starts entering, so rings sweep one after another.
    let delay: Double

    @State private var hovering = false
    /// Counts hovers, each redrawing the pace arc out from the fill.
    @State private var paceDraws = 0
    @Environment(\.revealDelay) private var base
    @Environment(\.panelRevealed) private var revealed
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.chartFill) private var fill

    var body: some View {
        Revealing { swept in ring(swept: swept || reduceMotion) }
            .onHover { inside in
                hovering = inside
                if inside, !reduceMotion { paceDraws += 1 }
            }
            .onChange(of: revealed) { _, isRevealed in
                if !isRevealed { hovering = false }
            }
    }

    @ViewBuilder
    private func ring(swept: Bool) -> some View {
        let band = Theme.Band(window: window, now: now)
        let usage = Theme.Band(percent: window.percent)
        let pace = window.pace(at: now)
        // Where the fill ends by the reset at this pace: the projection, or the whole ring when it runs out first.
        let ghost: Double? = switch pace {
        case .onPace(let projected) where projected > window.fraction: projected
        case .runsOut where window.fraction < 1: 1
        default: nil
        }
        let showsPace = hovering && pace != nil
        let warmth: Double = showsPace ? 1 : 0
        HStack(spacing: 8) {
            ZStack {
                KeyframeAnimator(initialValue: 1.0, trigger: paceDraws) { drawn in
                    let currentFill = swept ? window.fraction : 0
                    let currentGhost = ghost.map { swept ? window.fraction + ($0 - window.fraction) * drawn : 0 } ?? 0
                    if fill == .dither {
                        // The pace projection sweeps out on hover as the solid arc does, as a sparse dither past the fill.
                        DitherRing(fill: currentFill, ghost: currentGhost, warmth: warmth, target: window.fraction,
                                   startBand: usage, endBand: band)
                    } else {
                        SolidRing(fill: currentFill, ghost: currentGhost, warmth: warmth, target: window.fraction,
                                  ghostRoundCap: (ghost ?? 1) < 1, startBand: usage, endBand: band)
                    }
                } keyframes: { _ in
                    MoveKeyframe(0)
                    LinearKeyframe(1, duration: Motion.drawDuration, timingCurve: Motion.drawCurve)
                }
                .animation(reduceMotion ? nil : .timingCurve(0.2, 0.8, 0.2, 1, duration: 0.4), value: window.fraction)
                .animation(reduceMotion ? nil : .timingCurve(0.2, 0.8, 0.2, 1, duration: 0.4), value: ghost)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: warmth)
                .animation(reduceMotion ? nil : Motion.curve(swept, Motion.draw, delay: base + delay), value: swept)
                HStack(alignment: .firstTextBaseline, spacing: 0) {
                    Text("\(Int(window.percent.rounded()))")
                        .font(.system(size: 18, weight: .semibold))
                        .contentTransition(.numericText(value: window.percent))
                    Text("%")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                .foregroundStyle(usage == .critical ? AnyShapeStyle(Theme.critical) : AnyShapeStyle(.primary))
            }
            .padding(3)
            .frame(width: 66, height: 66)

            // Both texts share the column's fixed width so hover swaps cleanly without shifting the ring or
            // letting hidden pace copy widen one ring into its neighbor.
            ZStack(alignment: .leading) {
                resetText(nearLimit: usage == .critical, shown: !showsPace)
                if let pace {
                    paceText(pace, shown: showsPace)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .monospacedDigit()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(window.group.map { "\($0) " } ?? "")\(window.title) \(Format.percent(window.percent)) used"
            + (window.resetsAt.map { ", resets \(Format.clock($0, now: now))" } ?? "")
            + (pace.flatMap(paceNote) ?? ""))
    }

    /// At rest: the window, the time until it resets and the reset time.
    private func resetText(nearLimit: Bool, shown: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Text(window.shortLabel)
                    .foregroundStyle(.secondary)
                    .fixedSize()
                if nearLimit {
                    ViewThatFits(in: .horizontal) {
                        Text("▲ near limit")
                        Text("▲ limit")
                        Text("▲")
                    }
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(Theme.critical)
                }
            }
            .font(.system(size: 12))
            .swapLine(0, shown: shown)
            if let reset = window.resetsAt {
                let fullClock = Format.clock(reset, now: now)
                Text(Format.until(reset, now: now))
                    .font(.system(size: 15.5, weight: .semibold))
                    .swapLine(1, shown: shown)
                // The full tag when the column has room, else a shorter one; the tooltip always has it all.
                ViewThatFits(in: .horizontal) {
                    Text(fullClock)
                    Text(Format.clock(reset, now: now, compact: true))
                }
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
                .help(fullClock)
                .swapLine(2, shown: shown)
            }
        }
        .lineLimit(1)
    }

    /// On hover: when the window hits its limit at this pace, or where it ends by the reset.
    private func paceText(_ pace: Pace, shown: Bool) -> some View {
        // `compact` stands in for `small` when the column is too narrow for it, as the reset tag does.
        let (title, big, small, compact): (String, String, String, String) = switch pace {
        case .early: ("at this pace", "—", "too early to tell", "too early")
        case .onPace(let projected): ("at this pace", "~\(Format.percent(projected * 100))", "when it resets", "by reset")
        case .runsOut(let emptyAt, _):
            (emptyAt > now ? "runs out in" : "runs out", Format.until(emptyAt, now: now),
             Format.hour(emptyAt, now: now), Format.hour(emptyAt, now: now, compact: true))
        }
        return VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.system(size: 12)).foregroundStyle(.secondary)
                .swapLine(0, shown: shown)
            Text(big).font(.system(size: 15.5, weight: .semibold))
                .swapLine(1, shown: shown)
            ViewThatFits(in: .horizontal) {
                Text(small)
                Text(compact)
            }
            .font(.system(size: 11))
            .foregroundStyle(.tertiary)
            .help(small)
            .swapLine(2, shown: shown)
        }
        .lineLimit(1)
    }

    /// The projection for VoiceOver, which can't hover.
    private func paceNote(_ pace: Pace) -> String? {
        switch pace {
        case .early: nil
        case .onPace(let projected): ", on pace to end near \(Format.percent(projected * 100))"
        case .runsOut(let emptyAt, _): ", runs out around \(Format.hour(emptyAt, now: now, spoken: true)) at this pace"
        }
    }
}

/// Solid-fill counterpart to `DitherRing`: track, optional pace ghost in `endBand`, and an active arc anchored
/// in `startBand` that warms along a multi-stop angular gradient into `endBand` at its leading tip.
private struct SolidRing: View, Animatable {
    var fill: Double
    var ghost: Double
    var warmth: Double
    let target: Double
    let ghostRoundCap: Bool
    let startBand: Theme.Band
    let endBand: Theme.Band

    var animatableData: AnimatablePair<AnimatablePair<Double, Double>, Double> {
        get { AnimatablePair(AnimatablePair(fill, ghost), warmth) }
        set {
            fill = newValue.first.first
            ghost = newValue.first.second
            warmth = newValue.second
        }
    }

    var body: some View {
        let paceHot = endBand > startBand
        let ghostOpacity = paceHot ? 0.30 + 0.14 * warmth : 0.28
        ZStack {
            Circle().stroke(Theme.track, lineWidth: 7)
            if ghost > fill {
                Circle()
                    .trim(from: fill, to: ghost)
                    .stroke(endBand.color.opacity(ghostOpacity),
                            style: StrokeStyle(lineWidth: 7, lineCap: ghostRoundCap ? .round : .butt))
                    .rotationEffect(.degrees(-90))
            }
            if fill > 0.001 {
                if paceHot {
                    let stops = Theme.Band.gradientStops(from: startBand, to: endBand, fraction: max(fill, target),
                                                         power: Theme.Band.tipPower(warmth: warmth))
                    Circle()
                        .trim(from: 0, to: max(fill, 0.01))
                        .stroke(AngularGradient(stops: stops, center: .center), style: StrokeStyle(lineWidth: 7, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                } else {
                    Circle()
                        .trim(from: 0, to: max(fill, 0.01))
                        .stroke(startBand.color, style: StrokeStyle(lineWidth: 7, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
            }
        }
    }
}

import AppKit
import SwiftUI

/// Settings grouped by what they change: which limits are tracked, the menu bar item, the spend block, and
/// the app itself. Version, updates, privacy and Quit stay pinned in the header.
struct SettingsView: View {
    let store: UsageStore
    let updater: Updater
    /// macOS isn't showing the menu bar item, which the ring editor warns about.
    let menuBarHidden: Bool
    let maxBodyHeight: CGFloat
    @Binding var isModalOpen: Bool
    let onBack: () -> Void
    let onQuit: () -> Void

    @State private var showingPrivacy = false

    var body: some View {
        @Bindable var settings = store.settings
        @Bindable var updater = updater

        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .reveal(after: 0)

            AdaptiveScrollBody(maxHeight: maxBodyHeight) {
                VStack(alignment: .leading, spacing: 12) {
                    SettingsSection("Limits") {
                        providerBar
                        SettingsDivider(inset: 0)
                        AccountsSection(store: store, isModalOpen: $isModalOpen) {
                            alertsCell
                        }
                        ForEach(groupedProviders) { provider in
                            SettingsDivider(inset: 0)
                            SettingsRow("\(provider.displayName) models") { groupControl(provider) }
                        }
                    }
                    .reveal(after: Motion.step)

                    SettingsSection("Menu bar") {
                        MenuBarSection(store: store, menuBarHidden: menuBarHidden)
                    }
                    .reveal(after: Motion.step * 2)

                    SettingsSection("Spend", trailingTitle: ("Lists", width: 108)) {
                        HStack(spacing: 0) {
                            VStack(spacing: 0) {
                                spendInlineRow("Show") {
                                    PillPicker(options: SpendUnit.allCases.map { ($0, $0.label) }, selection: $settings.spendUnit, compact: true) {
                                        Image(systemName: $0.symbol).font(.system(size: 9.5, weight: .semibold))
                                    }
                                }
                                .help("What the spend block leads with and ranks by: dollars at API list prices, or tokens")
                                SettingsDivider(inset: 0)
                                spendInlineRow("Chart") {
                                    PillPicker(options: SpendView.allCases.map { ($0, $0.label) }, selection: $settings.spendView, compact: true) {
                                        Image(systemName: $0.symbol).font(.system(size: 9.5))
                                    }
                                }
                                SettingsDivider(inset: 0)
                                spendInlineRow("Colors") {
                                    SettingsMenuPicker(
                                        SpendColors.allCases.map { ($0, $0.label) },
                                        selection: $settings.spendColors,
                                        label: "Colors",
                                        help: "How the spend charts tell providers apart: gray steps or a color palette",
                                        menuImage: swatchImage
                                    ) { swatch($0) }
                                }
                                SettingsDivider(inset: 0)
                                spendInlineRow("Fill") {
                                    PillPicker(options: ChartFill.allCases.map { ($0, $0.label) }, selection: $settings.chartFill, compact: true)
                                }
                                .help("Solid fills, or a dot-matrix dither on the limit rings, spend bar, day chart and list bars")
                            }
                            .frame(maxWidth: .infinity)
                            SettingsVerticalDivider()
                            listSidebar
                                .frame(width: 108)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        SettingsDivider(inset: 0)
                        SettingsRow("Projects in Documents & Desktop") {
                            Toggle("Projects in Documents & Desktop", isOn: $settings.readProtectedFolders)
                                .labelsHidden()
                                .pointingHand()
                        }
                        .help("Read project folders in Documents, Desktop, Downloads, iCloud Drive, cloud storage and external drives: for their logos, and to count a subfolder or worktree toward its repository. macOS asks for access first.")
                    }
                    .reveal(after: Motion.step * 3)

                    SettingsSection("General") {
                        SettingsSplitRow {
                            HStack(spacing: 6) {
                                Text("Refresh")
                                Spacer(minLength: 4)
                                SettingsMenuPicker(
                                    AppSettings.refreshChoices.map { ($0, "\($0) min") },
                                    selection: Binding(
                                        get: { settings.refreshMinutes },
                                        set: { settings.refreshMinutes = $0; store.start() }),
                                    label: "Refresh interval",
                                    help: "How often limits are fetched")
                            }
                            .padding(.horizontal, 12)
                            .frame(height: 34)
                        } trailing: {
                            HStack(spacing: 6) {
                                Text("Open at login")
                                    .lineLimit(1)
                                Spacer(minLength: 4)
                                Toggle("Open at login", isOn: $settings.launchAtLogin)
                                    .labelsHidden()
                                    .pointingHand()
                            }
                            .padding(.horizontal, 12)
                            .frame(height: 34)
                            .help("Launch GlassUsage automatically when you log in")
                        }
                        if updater.isAvailable {
                            SettingsDivider(inset: 0)
                            SettingsRow("Update automatically") {
                                Toggle("Update automatically", isOn: $updater.automaticallyChecks)
                                    .labelsHidden()
                                    .pointingHand()
                            }
                        }
                    }
                    .reveal(after: Motion.step * 4)
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, 14)
            }
        }
        .toggleStyle(.switch)
        .controlSize(.mini)
        .tint(Theme.good)
    }

    private var header: some View {
        HStack(spacing: 6) {
            IconButton(symbol: "chevron.left", help: "Back", action: onBack)
            Text("Settings")
                .font(.system(size: 15, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            Spacer()
            Text(Updater.versionString)
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
                .help("GlassUsage \(Updater.versionString)")
                .accessibilityLabel("Version \(Updater.versionString)")
            if let version = updater.availableVersion {
                Button { updater.checkForUpdates() } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.down.circle.fill")
                        Text("Update to \(version)")
                    }
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .frame(height: 22)
                    .background(Capsule().fill(Theme.good))
                    .fixedSize()
                }
                .buttonStyle(.plain)
                .pointingHand()
                .help("GlassUsage \(version) is available")
                .accessibilityLabel("Update to GlassUsage \(version)")
            } else if updater.isAvailable {
                IconButton(symbol: "arrow.down.circle", help: "Check for updates") { updater.checkForUpdates() }
            }
            IconButton(symbol: "info.circle", help: "Privacy", active: showingPrivacy) { showingPrivacy.toggle() }
                .popover(isPresented: $showingPrivacy, arrowEdge: .bottom) { privacyNotes }
            IconButton(symbol: "power", help: "Quit GlassUsage (⌘Q)", action: onQuit)
                .keyboardShortcut("q")
        }
        .frame(height: 28)
        .padding(.leading, -6)
    }

    private var privacyNotes: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("**Limits.** Reads Claude Code's Keychain login and Codex's auth.json, and asks the Antigravity CLI (`agy -p /usage`). Additional accounts read their linked CLI profile folders or sign in through the provider's own CLI into an isolated local profile.")
            Text("**Spend.** Token spend comes from Claude Code, Codex CLI, Antigravity and omp logs on this Mac, priced with LiteLLM's public list.")
            Text("**Project folders.** Reads each project folder's app icon, logo or favicon, and its `.git` to find the repository a subfolder or worktree belongs to. Folders in Documents, Desktop, Downloads, cloud storage and external drives are only read once you turn that on, in Settings or under the Projects list.")
        }
        .font(.system(size: 11.5))
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: 272, alignment: .leading)
        .padding(12)
    }

    /// GlassUsage's page under System Settings › Notifications.
    private func openNotificationSettings() {
        let id = Bundle.main.bundleIdentifier ?? ""
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(id)") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: Controls

    /// Compact Alerts cell for the Limits split row alongside Accounts.
    private var alertsCell: some View {
        let settings = store.settings
        return HStack(spacing: 6) {
            Text("Alerts")
                .lineLimit(1)
            Spacer(minLength: 4)
            alertsControl
        }
        .padding(.horizontal, 12)
        .frame(height: 34)
        .help("Notify when a tracked limit reaches this level, and again when it resets")
        .task {
            if settings.limitAlert != .off { await store.alerts.refreshPermission() }
        }
    }

    /// The alert level, and a way to System Settings when macOS blocks the notifications.
    @ViewBuilder
    private var alertsControl: some View {
        let settings = store.settings
        HStack(spacing: 4) {
            if settings.limitAlert != .off && store.alerts.isBlocked {
                Button { openNotificationSettings() } label: {
                    Image(systemName: "bell.slash.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.warning)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .pointingHand()
                .help("Notifications are off for GlassUsage. Click to allow them in System Settings.")
                .accessibilityLabel("Allow notifications in System Settings")
            }
            SettingsMenuPicker(
                LimitAlertLevel.allCases.map { ($0, $0.label) },
                selection: Binding(
                    get: { settings.limitAlert },
                    set: { level in
                        settings.limitAlert = level
                        if level != .off { Task { await store.alerts.requestPermission() } }
                    }),
                label: "Limit alerts",
                help: "Notify when a tracked limit reaches this level")
        }
    }

    /// The three providers as stripes in `colors`, so each option shows its palette; graphite's gray steps are
    /// parted by a hairline, as in its charts.
    private func swatch(_ colors: SpendColors) -> some View {
        let palette = SpendPalette(style: colors, providers: ProviderID.allCases)
        return HStack(spacing: colors == .graphite ? Swatch.gap : 0) {
            ForEach(ProviderID.allCases) { Rectangle().fill(palette.color(for: $0)).frame(width: Swatch.stripe) }
        }
        .frame(height: Swatch.height)
        .clipShape(RoundedRectangle(cornerRadius: Swatch.radius))
    }

    /// `swatch` for the Colors menu. AppKit draws it when the menu shows, so the colors match the menu's appearance.
    private func swatchImage(_ colors: SpendColors) -> NSImage {
        let fills = colors == .graphite
            ? SpendPalette.grays[ProviderID.allCases.count - 1].map { NSColor.labelColor.withAlphaComponent($0) }
            : ProviderID.allCases.map { Theme.nsColor(for: $0, in: colors) }
        let gap = colors == .graphite ? Swatch.gap : 0
        let size = NSSize(width: CGFloat(fills.count) * Swatch.stripe + CGFloat(fills.count - 1) * gap, height: Swatch.height)
        return NSImage(size: size, flipped: false) { rect in
            NSBezierPath(roundedRect: rect, xRadius: Swatch.radius, yRadius: Swatch.radius).addClip()
            for (index, fill) in fills.enumerated() {
                fill.setFill()
                NSRect(x: CGFloat(index) * (Swatch.stripe + gap), y: 0, width: Swatch.stripe, height: rect.height).fill()
            }
            return true
        }
    }

    private enum Swatch {
        static let stripe: CGFloat = 4
        static let gap: CGFloat = 1
        static let height: CGFloat = 11
        static let radius: CGFloat = 2.5
    }

    // MARK: Providers & Chips

    /// Single horizontal bar of providers (`Claude | Codex | Antigravity`) separated by crisp vertical hairlines.
    private var providerBar: some View {
        let all = ProviderID.allCases
        return HStack(spacing: 0) {
            ForEach(all.indices, id: \.self) { index in
                if index > 0 { SettingsVerticalDivider() }
                providerCell(all[index])
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    /// One segment of the provider bar: toggles tracking on/off, showing account count or connection status.
    private func providerCell(_ provider: ProviderID) -> some View {
        let settings = store.settings
        let on = settings.isEnabled(provider)
        let accounts = settings.accounts(for: provider)
        let states = accounts.map { store.state(forAccount: $0.id) }
        let anyConnected = states.contains { $0.snapshot != nil }
        let error = on && !anyConnected ? states.compactMap(\.error).first : nil

        return Button {
            settings.setEnabled(provider, !on)
            if !on { Task { await store.refresh() } }
        } label: {
            HStack(spacing: 5) {
                ProviderLogo(provider: provider, size: 12).opacity(on ? 1 : 0.4)
                VStack(alignment: .leading, spacing: 0) {
                    Text(provider.displayName)
                        .font(.system(size: 11.5, weight: on ? .medium : .regular))
                        .foregroundStyle(on ? .primary : .tertiary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                    if let error {
                        Text(error.isNotConnected ? "not signed in" : "unreachable")
                            .font(.system(size: 9))
                            .foregroundStyle(Theme.warning)
                            .lineLimit(1)
                    } else if accounts.count > 1 {
                        Text("\(accounts.count) accounts")
                            .font(.system(size: 9))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 3)
                if error != nil {
                    Circle()
                        .fill(Theme.warning)
                        .frame(width: 5.5, height: 5.5)
                } else if on {
                    Circle()
                        .fill(Theme.good)
                        .frame(width: 5.5, height: 5.5)
                } else {
                    Circle()
                        .strokeBorder(Theme.hair, lineWidth: 1)
                        .frame(width: 5.5, height: 5.5)
                }
            }
            .padding(.horizontal, 9)
            .frame(maxWidth: .infinity)
            .frame(height: 36)
            .background(on ? Theme.fill1 : .clear)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .pointingHand()
        .help(error.map { $0.isNotConnected ? provider.signInHint : $0.errorDescription ?? "" }
            ?? (on ? "Stop tracking \(provider.displayName)" : "Track \(provider.displayName) limits"))
        .accessibilityLabel("Track \(provider.displayName)")
        .accessibilityValue(error.map { $0.isNotConnected ? "Not signed in" : "Unreachable" } ?? (on ? "On" : "Off"))
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    /// Compact single-line row inside the left column of the asymmetric Spend card.
    private func spendInlineRow<Control: View>(_ title: String, @ViewBuilder control: () -> Control) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.system(size: 12.5))
                .lineLimit(1)
            Spacer(minLength: 4)
            control()
        }
        .padding(.horizontal, 10)
        .frame(height: 34)
    }

    /// Vertical breakdown toggle column (`Models` / `Projects` / `Sources`) sitting beside the Spend controls.
    private var listSidebar: some View {
        let items = SpendBreakdown.allCases
        return VStack(spacing: 0) {
            ForEach(items.indices, id: \.self) { index in
                if index > 0 { SettingsDivider(inset: 0) }
                listSidebarCell(items[index])
            }
        }
    }

    /// Offers or drops one of the lists under the spend chart; with all of them off the list goes.
    private func listSidebarCell(_ list: SpendBreakdown) -> some View {
        let settings = store.settings
        let on = settings.spendLists.contains(list)
        return Button {
            if on { settings.spendLists.remove(list) } else { settings.spendLists.insert(list) }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: list.symbol)
                    .font(.system(size: 10))
                    .foregroundStyle(on ? .primary : .tertiary)
                    .frame(width: 12)
                Text(list.label)
                    .font(.system(size: 11.5, weight: on ? .medium : .regular))
                    .foregroundStyle(on ? .primary : .tertiary)
                    .lineLimit(1)
                Spacer(minLength: 2)
                if on {
                    Image(systemName: "checkmark")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(on ? Theme.fill1 : .clear)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .pointingHand()
        .help(on ? "Hide the \(list.label.lowercased()) list under the spend chart" : "Show \(list.label.lowercased()) under the spend chart")
        .accessibilityLabel("\(list.label) list")
        .accessibilityValue(on ? "On" : "Off")
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    /// Tracked providers that meter model groups separately, so the panel has a group to open on.
    private var groupedProviders: [ProviderID] {
        store.settings.enabledProviders.filter { (store.state(for: $0).snapshot?.groups.count ?? 0) > 1 }
    }

    /// The model group the panel opens on; a group the provider stopped reporting reads as the default.
    private func groupControl(_ provider: ProviderID) -> some View {
        let settings = store.settings
        let groups = store.state(for: provider).snapshot?.groups ?? []
        let options: [(value: String?, label: String)] = [(nil, "Closest to limit")] + groups.map { ($0, $0) }
        return SettingsMenuPicker(
            options,
            selection: Binding(
                get: { settings.panelGroup(for: provider).flatMap { groups.contains($0) ? $0 : nil } },
                set: { settings.setPanelGroup($0, for: provider) }),
            label: "\(provider.displayName) models",
            help: "The \(provider.displayName) model group the panel opens on")
    }
}

// MARK: Shared Settings Building Blocks

/// A titled card of rows; areas of the app each get one.
struct SettingsSection<Content: View>: View {
    let title: String
    let trailingTitle: (label: String, width: CGFloat)?
    @ViewBuilder let content: () -> Content

    init(_ title: String, trailingTitle: (String, width: CGFloat)? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.trailingTitle = trailingTitle.map { ($0.0, $0.width) }
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 0) {
                Text(title)
                    .padding(.leading, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityAddTraits(.isHeader)
                if let trailingTitle {
                    Text(trailingTitle.label)
                        .padding(.leading, 8)
                        .frame(width: trailingTitle.width, alignment: .leading)
                        .accessibilityAddTraits(.isHeader)
                }
            }
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.tertiary)
            VStack(spacing: 0) { content() }
                .background(RoundedRectangle(cornerRadius: 10).fill(Theme.fill1))
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.cardBorder, lineWidth: 0.5))
        }
    }
}

struct SettingsDivider: View {
    var inset: CGFloat = 12

    var body: some View {
        Rectangle().fill(Theme.hair).frame(height: 0.5).padding(.leading, inset)
            .accessibilityHidden(true)
    }
}

struct SettingsVerticalDivider: View {
    var body: some View {
        Rectangle().fill(Theme.hair).frame(width: 0.5)
            .accessibilityHidden(true)
    }
}

/// Two equal-width cells sitting side by side separated by a vertical hairline divider.
struct SettingsSplitRow<Leading: View, Trailing: View>: View {
    @ViewBuilder let leading: () -> Leading
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 0) {
            leading().frame(maxWidth: .infinity, alignment: .leading)
            SettingsVerticalDivider()
            trailing().frame(maxWidth: .infinity, alignment: .leading)
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct SettingsRow<Control: View>: View {
    let label: String
    @ViewBuilder let control: () -> Control

    init(_ label: String, @ViewBuilder control: @escaping () -> Control) {
        self.label = label
        self.control = control
    }

    var body: some View {
        HStack {
            Text(label)
            Spacer()
            control()
        }
        .padding(.horizontal, 12)
        .frame(height: 32)
    }
}

/// A compact value that opens a menu of `options`: for settings set once and rarely revisited. The menu is
/// AppKit's: SwiftUI's `Menu` shows its items disabled in this non-activating panel, so nothing could be picked.
/// Anchors to the button's view frame so keyboard and VoiceOver activation open the menu right at the control.
struct SettingsMenuPicker<Value: Hashable, Icon: View>: View {
    let options: [(value: Value, label: String)]
    @Binding var selection: Value
    let label: String
    let help: String
    let menuImage: (Value) -> NSImage?
    @ViewBuilder let icon: (Value) -> Icon

    @State private var anchorBox = AnchorBox()
    @State private var hovering = false
    @Environment(\.panelRevealed) private var revealed

    init(_ options: [(value: Value, label: String)], selection: Binding<Value>, label: String, help: String,
         menuImage: @escaping (Value) -> NSImage? = { _ in nil }, @ViewBuilder icon: @escaping (Value) -> Icon) {
        self.options = options
        _selection = selection
        self.label = label
        self.help = help
        self.menuImage = menuImage
        self.icon = icon
    }

    var body: some View {
        let selected = options.firstIndex { $0.value == selection }
        let selectedLabel = selected.map { options[$0].label } ?? ""
        Button {
            OptionMenu.popUp(
                options.map { ($0.label, menuImage($0.value)) },
                selected: selected,
                anchor: anchorBox.view
            ) { selection = options[$0].value }
        } label: {
            HStack(spacing: 5) {
                icon(selection)
                Text(selectedLabel)
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .font(.system(size: 11.5, weight: .medium))
            .padding(.leading, 9)
            .padding(.trailing, 7)
            .frame(height: 24)
            .background {
                RoundedRectangle(cornerRadius: 8).fill(Theme.fill2)
                if hovering {
                    RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.18), lineWidth: 0.75)
                }
            }
            .background(MenuAnchorView(box: anchorBox))
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .pointingHand()
        .fixedSize()
        .onHover { hovering = $0 }
        .onChange(of: revealed) { _, isRevealed in if !isRevealed { hovering = false } }
        .help(help)
        .accessibilityLabel(label)
        .accessibilityValue(selectedLabel)
        .accessibilityHint(help == label ? "" : help)
    }

    private final class AnchorBox {
        weak var view: NSView?
    }

    private struct MenuAnchorView: NSViewRepresentable {
        let box: AnchorBox
        func makeNSView(context: Context) -> NSView {
            let view = NSView()
            box.view = view
            return view
        }
        func updateNSView(_ nsView: NSView, context: Context) { box.view = nsView }
    }
}

extension SettingsMenuPicker where Icon == EmptyView {
    init(_ options: [(value: Value, label: String)], selection: Binding<Value>, label: String, help: String) {
        self.init(options, selection: selection, label: label, help: help, menuImage: { _ in nil }) { _ in EmptyView() }
    }
}

extension View {
    /// Toggle chip in the settings strip: filled when selected, a hairline outline otherwise.
    /// `outlined` adds a ring to the selected chip, marking a single pick rather than an on/off toggle.
    func chip(selected: Bool, outlined: Bool = false) -> some View {
        let shape = RoundedRectangle(cornerRadius: 9)
        return font(.system(size: 11.5))
            .foregroundStyle(selected ? .primary : .tertiary)
            .frame(height: 26)
            .background {
                if selected {
                    shape.fill(Theme.fill2)
                    if outlined { shape.strokeBorder(Color.primary.opacity(0.32), lineWidth: 1) }
                } else {
                    shape.strokeBorder(Theme.fill2, lineWidth: 0.75)
                }
            }
            .contentShape(shape)
            .pointingHand()
    }
}

private extension SpendBreakdown {
    var symbol: String {
        switch self {
        case .models: "cpu"
        case .projects: "folder"
        case .sources: "terminal"
        }
    }
}

/// Lays chips out left to right, wrapping to a new line when the row is full.
struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    private struct Row {
        var indices: [Int] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = rows(fitting: proposal.width ?? .infinity, subviews: subviews)
        let height = rows.reduce(0) { $0 + $1.height } + spacing * CGFloat(max(rows.count - 1, 0))
        return CGSize(width: proposal.width ?? rows.map(\.width).max() ?? 0, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in rows(fitting: bounds.width, subviews: subviews) {
            var x = bounds.minX
            for index in row.indices {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: y + (row.height - size.height) / 2), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + spacing
        }
    }

    private func rows(fitting width: CGFloat, subviews: Subviews) -> [Row] {
        var rows = [Row()]
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            if let last = rows.last, !last.indices.isEmpty, last.width + spacing + size.width > width {
                rows.append(Row())
            }
            rows[rows.count - 1].width += (rows[rows.count - 1].indices.isEmpty ? 0 : spacing) + size.width
            rows[rows.count - 1].height = max(rows[rows.count - 1].height, size.height)
            rows[rows.count - 1].indices.append(index)
        }
        return rows
    }
}

/// The settings dropdowns' menu, anchored to the control view when available (so keyboard and VoiceOver
/// activation open right at the button) or falling back to the pointer position.
private enum OptionMenu {
    static func popUp(_ items: [(label: String, image: NSImage?)], selected: Int?, anchor: NSView?,
                      choose: @escaping (Int) -> Void) {
        let handler = Handler(choose: choose)
        let menu = NSMenu()
        for (index, option) in items.enumerated() {
            let item = NSMenuItem(title: option.label, action: #selector(Handler.pick(_:)), keyEquivalent: "")
            item.target = handler
            item.tag = index
            item.image = option.image
            item.state = index == selected ? .on : .off
            menu.addItem(item)
        }
        let positioned = selected.flatMap { menu.item(at: $0) }
        // Runs the menu until it closes; the items only hold the handler weakly.
        withExtendedLifetime(handler) {
            if let anchor, anchor.window != nil {
                let origin = NSPoint(x: 0, y: anchor.isFlipped ? anchor.bounds.height : 0)
                _ = menu.popUp(positioning: positioned, at: origin, in: anchor)
            } else {
                _ = menu.popUp(positioning: positioned, at: NSEvent.mouseLocation, in: nil)
            }
        }
    }

    private final class Handler: NSObject {
        let choose: (Int) -> Void
        init(choose: @escaping (Int) -> Void) { self.choose = choose }
        @objc func pick(_ item: NSMenuItem) { choose(item.tag) }
    }
}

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
                        FlowLayout { ForEach(ProviderID.allCases) { trackChip($0) } }
                            .padding(8)
                        SettingsDivider()
                        AccountsSection(store: store, isModalOpen: $isModalOpen)
                        SettingsDivider()
                        SettingsRow("Limit alerts") { alertsControl }
                            .help("Notify when a tracked limit reaches this level, and again when it resets")
                            .task {
                                if settings.limitAlert != .off { await store.alerts.refreshPermission() }
                            }
                        ForEach(groupedProviders) { provider in
                            SettingsDivider()
                            SettingsRow("\(provider.displayName) models") { groupControl(provider) }
                        }
                    }
                    .reveal(after: Motion.step)

                    SettingsSection("Menu bar") {
                        MenuBarSection(store: store, menuBarHidden: menuBarHidden)
                        SettingsDivider()
                        SettingsRow("Open on hover") {
                            Toggle("Open on hover", isOn: $settings.openOnHover)
                                .labelsHidden()
                                .pointingHand()
                        }
                    }
                    .reveal(after: Motion.step * 2)

                    SettingsSection("Spend") {
                        SettingsRow("Show") {
                            PillPicker(options: SpendUnit.allCases.map { ($0, $0.label) }, selection: $settings.spendUnit) {
                                Image(systemName: $0.symbol).font(.system(size: 9.5, weight: .semibold))
                            }
                        }
                        .help("What the spend block leads with and ranks by: dollars at API list prices, or tokens")
                        SettingsDivider()
                        SettingsRow("Chart") {
                            PillPicker(options: SpendView.allCases.map { ($0, $0.label) }, selection: $settings.spendView) {
                                Image(systemName: $0.symbol).font(.system(size: 9.5))
                            }
                        }
                        SettingsDivider()
                        SettingsRow("Colors") {
                            SettingsMenuPicker(
                                SpendColors.allCases.map { ($0, $0.label) },
                                selection: $settings.spendColors,
                                label: "Colors",
                                help: "How the spend charts tell providers apart: gray steps or a color palette",
                                menuImage: swatchImage
                            ) { swatch($0) }
                        }
                        SettingsDivider()
                        SettingsRow("Fill") {
                            PillPicker(options: ChartFill.allCases.map { ($0, $0.label) }, selection: $settings.chartFill)
                        }
                        .help("Solid fills, or a dot-matrix dither on the limit rings, spend bar, day chart and list bars")
                        SettingsDivider()
                        SettingsRow("Lists") {
                            HStack(spacing: 5) { ForEach(SpendBreakdown.allCases, id: \.self) { listChip($0) } }
                        }
                        SettingsDivider()
                        SettingsRow("Projects in Documents & Desktop") {
                            Toggle("Projects in Documents & Desktop", isOn: $settings.readProtectedFolders)
                                .labelsHidden()
                                .pointingHand()
                        }
                        .help("Read project folders in Documents, Desktop, Downloads, iCloud Drive, cloud storage and external drives: for their logos, and to count a subfolder or worktree toward its repository. macOS asks for access first.")
                    }
                    .reveal(after: Motion.step * 3)

                    SettingsSection("General") {
                        SettingsRow("Refresh every") {
                            SettingsMenuPicker(
                                AppSettings.refreshChoices.map { ($0, "\($0) min") },
                                selection: Binding(
                                    get: { settings.refreshMinutes },
                                    set: { settings.refreshMinutes = $0; store.start() }),
                                label: "Refresh interval",
                                help: "How often limits are fetched")
                        }
                        SettingsDivider()
                        SettingsRow("Launch at login") {
                            Toggle("Launch at login", isOn: $settings.launchAtLogin)
                                .labelsHidden()
                                .pointingHand()
                        }
                        if updater.isAvailable {
                            SettingsDivider()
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
            Text("**Limits.** Reads Claude Code's Keychain login and Codex's auth.json, and asks the Antigravity and Muse Code CLIs (`agy -p /usage`, `muse usage`). Additional accounts read their linked CLI profile folders or sign in through the provider's own CLI into an isolated local profile.")
            Text("**Spend.** Token spend comes from Claude Code, Codex CLI, Antigravity, Muse Code and omp logs on this Mac, priced with LiteLLM's public list.")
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

    /// The four providers as stripes in `colors`, so each option shows its palette; graphite's gray steps are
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

    // MARK: Chips

    /// Turns a provider's limits on or off; a tracked provider without any connected account says why.
    private func trackChip(_ provider: ProviderID) -> some View {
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
                ProviderLogo(provider: provider, size: 12).opacity(on ? 1 : 0.45)
                Text(provider.displayName)
                if accounts.count > 1 {
                    Text("×\(accounts.count)").foregroundStyle(.tertiary)
                }
                if let error {
                    Text("· \(error.isNotConnected ? "not signed in" : "unreachable")").foregroundStyle(Theme.warning)
                }
            }
            .padding(.horizontal, 9)
            .chip(selected: on)
        }
        .buttonStyle(.plain)
        .help(error.map { $0.isNotConnected ? provider.signInHint : $0.errorDescription ?? "" }
            ?? (on ? "Stop tracking \(provider.displayName)" : "Track \(provider.displayName) limits"))
        .accessibilityLabel("Track \(provider.displayName)")
        .accessibilityValue(error.map { $0.isNotConnected ? "Not signed in" : "Unreachable" } ?? (on ? "On" : "Off"))
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    /// Offers or drops one of the lists under the spend chart; with all of them off the list goes.
    private func listChip(_ list: SpendBreakdown) -> some View {
        let settings = store.settings
        let on = settings.spendLists.contains(list)
        return Button {
            if on { settings.spendLists.remove(list) } else { settings.spendLists.insert(list) }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: list.symbol).font(.system(size: 10)).opacity(on ? 1 : 0.6)
                Text(list.label)
            }
            .padding(.horizontal, 9)
            .chip(selected: on)
        }
        .buttonStyle(.plain)
        .help(on ? "Hide the \(list.label.lowercased()) list under the spend chart" : "Show \(list.label.lowercased()) under the spend chart")
        .accessibilityLabel("\(list.label) list")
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
    @ViewBuilder let content: () -> Content

    init(_ title: String, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.tertiary)
                .padding(.leading, 12)
                .accessibilityAddTraits(.isHeader)
            VStack(spacing: 0) { content() }
                .background(RoundedRectangle(cornerRadius: 10).fill(Theme.fill1))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.cardBorder, lineWidth: 0.5))
        }
    }
}

struct SettingsDivider: View {
    var body: some View {
        Rectangle().fill(Theme.hair).frame(height: 0.5).padding(.leading, 12)
            .accessibilityHidden(true)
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

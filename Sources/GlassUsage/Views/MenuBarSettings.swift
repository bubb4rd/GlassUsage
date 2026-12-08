import AppKit
import SwiftUI

/// The ring, or the icon when there are several, Settings' menu bar editor is changing.
struct RingSelection: Equatable {
    var icon = 0
    var slot: RingSlot = .outer
}

/// Settings' menu bar rings: presets drawn as the menu bar would show them, then the layout's rings (or icons).
/// Clicking one opens its provider, window, model group and percentage below; clicking it again closes them, so
/// the section stays short until something is being changed. Edits show in the menu bar at once.
struct MenuBarSection: View {
    let store: UsageStore
    let menuBarHidden: Bool

    /// The ring, or with several icons the icon, the menu bar editor is changing; nil while it's closed.
    @State private var ringSelection: RingSelection?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        @Bindable var settings = store.settings
        let tracked = settings.enabledProviders
        if tracked.isEmpty {
            HStack(spacing: 0) {
                Text("Turn on a provider")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                SettingsVerticalDivider()
                hoverCell(isOn: $settings.openOnHover)
            }
            .fixedSize(horizontal: false, vertical: true)
        } else {
            ringTiles(tracked: tracked)
            SettingsDivider(inset: 0)
            HStack(spacing: 0) {
                ringButtons(tracked: tracked)
                    .frame(maxWidth: .infinity, alignment: .leading)
                SettingsVerticalDivider()
                hoverCell(isOn: $settings.openOnHover)
            }
            .fixedSize(horizontal: false, vertical: true)
            if menuBarHidden {
                SettingsDivider(inset: 0)
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.warning)
                        .padding(.top, 1)
                    Text("Your menu bar is too full to show this. Try fewer icons or turn percentages off.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .transition(.opacity)
                .accessibilityElement(children: .combine)
            }
            if let picked = selection(in: store.settings.menuBarLayout) {
                ringInspector(tracked: tracked, icon: picked.icon, slot: picked.slot, showsSlotPicker: picked.isMixed)
            }
        }
    }

    private func hoverCell(isOn: Binding<Bool>) -> some View {
        VStack(spacing: 3) {
            Text("Hover")
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
            Toggle("Open on hover", isOn: isOn)
                .labelsHidden()
                .pointingHand()
        }
        .frame(width: 66)
        .padding(.vertical, 6)
        .help("Peek at usage by hovering the menu bar icon, in addition to clicking")
    }

    /// The selection fitted to `layout`: with one icon a ring of it, with several an icon (plus a slot when its
    /// outer and inner rings point at different providers, accounts, or groups). Nil while nothing is being edited.
    private func selection(in layout: MenuBarLayout) -> (icon: Int, slot: RingSlot?, isMixed: Bool)? {
        guard let ringSelection, !layout.icons.isEmpty else { return nil }
        if layout.icons.count == 1 {
            return (0, layout.icons[0].inner == nil ? .outer : ringSelection.slot, false)
        }
        let index = min(ringSelection.icon, layout.icons.count - 1)
        let icon = layout.icons[index]
        let isMixed = icon.inner.map { inner in
            inner.provider != icon.outer.provider
                || inner.accountID != icon.outer.accountID
                || inner.group != icon.outer.group
        } ?? false
        return (index, isMixed ? ringSelection.slot : nil, isMixed)
    }

    /// Opens or closes the editing rows, resizing the panel with them.
    private func select(_ selection: RingSelection?) {
        withAnimation(reduceMotion ? nil : UsagePanelView.resize) { ringSelection = selection }
    }

    private func editIcon(_ index: Int, _ change: (inout MenuBarIcon) -> Void) {
        store.settings.editMenuBarLayout { layout in
            guard index < layout.icons.count else { return }
            change(&layout.icons[index])
        }
    }

    // MARK: Presets

    /// The presets, and the custom layout when there is one, each as a slice of menu bar with live readings.
    private func ringTiles(tracked: [ProviderID]) -> some View {
        let settings = store.settings
        let layout = settings.menuBarLayout
        let presets = layout.presets(tracked: tracked, accounts: settings.accountsByProvider)
        func isPreset(_ candidate: MenuBarLayout) -> Bool { presets.contains { $0.layout == candidate } }
        let custom = isPreset(layout) ? settings.customMenuBarLayout.flatMap { isPreset($0) ? nil : $0 } : layout
        let tiles: [(label: String, layout: MenuBarLayout, image: NSImage)] =
            (presets.map { ($0.preset.label, $0.layout) } + (custom.map { [("Custom", $0)] } ?? []))
                .map { ($0.0, $0.1, StatusIcon.image(store.menuBarIcons($0.1))) }

        return VStack(alignment: .leading, spacing: 0) {
            Text("Rings")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
                .padding(.leading, 12)
                .padding(.top, 8)
            // One row: full size when it fits, a little smaller when it doesn't, and wrapping only when even the
            // smaller tiles are too wide (a wide custom layout).
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    ForEach(tiles, id: \.label) { ringTile($0.label, $0.layout, image: $0.image, selected: $0.layout == layout) }
                }
                HStack(spacing: 4) {
                    ForEach(tiles, id: \.label) { ringTile($0.label, $0.layout, image: $0.image, selected: $0.layout == layout, scale: 0.8) }
                }
                FlowLayout {
                    ForEach(tiles, id: \.label) { ringTile($0.label, $0.layout, image: $0.image, selected: $0.layout == layout) }
                }
            }
            .padding(8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// `scale` shrinks the slice of menu bar with its padding, for a row that doesn't fit at full size.
    private func ringTile(_ label: String, _ layout: MenuBarLayout, image: NSImage, selected: Bool, scale: CGFloat = 1) -> some View {
        let shape = RoundedRectangle(cornerRadius: 9 * scale)
        let isDark = colorScheme == .dark
        let fillColor: Color = isDark
            ? Color(red: 38 / 255, green: 38 / 255, blue: 54 / 255).opacity(selected ? 0.82 : 0.52)
            : Color.primary.opacity(selected ? 0.13 : 0.055)
        let glyphColor: Color = isDark
            ? .white.opacity(selected ? 0.96 : 0.72)
            : Color.primary.opacity(selected ? 0.94 : 0.65)
        let borderOpacity: Double = if selected {
            contrast == .increased ? 0.75 : (isDark ? 0.5 : 0.36)
        } else {
            contrast == .increased ? 0.25 : 0.10
        }
        let borderColor: Color = isDark ? .white.opacity(borderOpacity) : Color.primary.opacity(borderOpacity)

        return Button {
            store.settings.menuBarLayout = layout
            select(nil)
        } label: {
            Image(nsImage: image)
                .resizable()
                .renderingMode(.template)
                .frame(width: image.size.width * scale, height: image.size.height * scale)
                .foregroundStyle(glyphColor)
                .padding(.horizontal, 7 * scale)
                .frame(height: 28 * scale)
                .background(shape.fill(fillColor))
                .overlay { shape.strokeBorder(borderColor, lineWidth: selected ? 1 : 0.5) }
                .contentShape(shape)
        }
        .buttonStyle(.plain)
        .pointingHand()
        .help(label)
        .accessibilityLabel("\(label) menu bar rings")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // MARK: Rings

    /// With one icon its rings, otherwise the icons; then a button to add a ring or an icon.
    private func ringButtons(tracked: [ProviderID]) -> some View {
        let settings = store.settings
        let layout = settings.menuBarLayout
        let selected = selection(in: layout)
        let shape = RoundedRectangle(cornerRadius: 9)

        return FlowLayout(spacing: 5) {
            if layout.icons.count == 1 {
                let icon = layout.icons[0]
                ForEach([RingSlot.outer, .inner].filter { icon[$0] != nil }, id: \.self) { slot in
                    let source = icon[slot]!
                    let accountTag = ringAccountTag(source)
                    let chipLabel = accountTag.map { "\($0) · \(source.window.label)" } ?? source.window.label
                    RingButton(glyph: StatusIcon.glyph(outer: .init(fraction: 0.68, dimmed: slot != .outer),
                                                       inner: icon.inner.map { _ in .init(fraction: 0.42, dimmed: slot != .inner) }),
                               providers: [source.provider], tracked: tracked, label: chipLabel,
                               selected: slot == selected?.slot,
                               help: "\(slot == .outer ? "Outer" : "Inner") ring: \(ringTargetName(source)) \(source.window.label.lowercased())",
                               onSelect: { select(selected?.slot == slot ? nil : RingSelection(icon: 0, slot: slot)) },
                               onRemove: icon.inner == nil ? nil : {
                                   editIcon(0) { $0.removeRing(slot) }
                                   select(nil)
                               })
                }
            } else {
                ForEach(layout.icons.indices, id: \.self) { index in
                    let icon = layout.icons[index]
                    let providers = icon.providers
                    let accountTag = ringAccountTag(icon.outer)
                    RingButton(glyph: StatusIcon.glyph(outer: .init(fraction: 0.68),
                                                       inner: icon.inner.map { _ in .init(fraction: 0.42) }),
                               providers: providers, tracked: tracked, label: accountTag, selected: index == selected?.icon,
                               help: "Icon \(index + 1): \(icon.rings.map(ringTargetName).unique().joined(separator: " and "))",
                               onSelect: { select(selected?.icon == index ? nil : RingSelection(icon: index)) },
                               onRemove: {
                                   settings.editMenuBarLayout { layout in
                                       guard index < layout.icons.count else { return }
                                       layout.removeIcon(at: index)
                                   }
                                   select(nil)
                               })
                }
            }
            if layout.canAdd {
                let addsRing = layout.icons.count == 1 && layout.icons[0].inner == nil
                Button {
                    var added: Int?
                    settings.editMenuBarLayout { added = $0.add(tracked: tracked, accounts: settings.accountsByProvider) }
                    if let added { select(RingSelection(icon: added, slot: addsRing ? .inner : .outer)) }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 30, height: 26)
                        .background(shape.strokeBorder(Color.primary.opacity(0.22), style: StrokeStyle(lineWidth: 0.75, dash: [2.5, 2])))
                        .contentShape(shape)
                }
                .buttonStyle(.plain)
                .pointingHand()
                .help(addsRing ? "Add a ring inside" : "Add an icon")
                .accessibilityLabel(addsRing ? "Add a ring inside" : "Add an icon")
            }
        }
        .padding(8)
    }

    private func ringAccountTag(_ source: RingSource) -> String? {
        let accounts = store.settings.accounts(for: source.provider)
        guard accounts.count > 1, let id = source.accountID,
              let account = accounts.first(where: { $0.id == id }) else { return nil }
        return account.displayLabel
    }

    private func ringTargetName(_ source: RingSource) -> String {
        if let tag = ringAccountTag(source) { return "\(source.provider.displayName) (\(tag))" }
        return source.provider.displayName
    }

    // MARK: Picked ring

    /// The picked ring's (or icon's) provider, account, window, model group and percentage.
    @ViewBuilder
    private func ringInspector(tracked: [ProviderID], icon index: Int, slot: RingSlot?, showsSlotPicker: Bool) -> some View {
        let layout = store.settings.menuBarLayout
        if index < layout.icons.count {
            let icon = layout.icons[index]
            let source = slot.flatMap { icon[$0] } ?? icon.outer
            let providerAccounts = store.settings.accounts(for: source.provider)
            let resolvedState = source.accountID.map { store.state(forAccount: $0) } ?? store.state(for: source.provider)
            let groups = resolvedState.snapshot?.groups ?? []

            if showsSlotPicker, let slot {
                SettingsDivider(inset: 0)
                SettingsRow("Ring") {
                    PillPicker(options: [(RingSlot.outer, "Outer"), (.inner, "Inner")], selection: Binding(
                        get: { slot },
                        set: { ringSelection = RingSelection(icon: index, slot: $0) }))
                }
                .help("This icon's outer and inner rings track different sources; pick which ring to edit")
            }
            SettingsDivider(inset: showsSlotPicker ? 12 : 0)
            SettingsRow("Provider") {
                HStack(spacing: 4) {
                    ForEach(tracked) { provider in
                        let on = provider == source.provider
                        Button {
                            editIcon(index) { icon in
                                if let slot { icon.setProvider(provider, slot: slot) } else { icon.setProvider(provider) }
                            }
                        } label: {
                            ProviderLogo(provider: provider, size: 13)
                                .opacity(on ? 1 : 0.55)
                                .frame(width: 28)
                                .chip(selected: on, outlined: true)
                        }
                        .buttonStyle(.plain)
                        .help(provider.displayName)
                        .accessibilityLabel(provider.displayName)
                        .accessibilityAddTraits(on ? .isSelected : [])
                    }
                }
            }
            if providerAccounts.count > 1 {
                SettingsDivider()
                SettingsRow("Account") {
                    let options: [(value: String?, label: String)] =
                        [(nil, "Closest to limit")] + providerAccounts.map { ($0.id, $0.displayLabel) }
                    SettingsMenuPicker(
                        options,
                        selection: Binding(
                            get: { source.accountID.flatMap { id in providerAccounts.contains { $0.id == id } ? id : nil } },
                            set: { accountID in
                                editIcon(index) { icon in
                                    if let slot { icon.setAccount(accountID, slot: slot) } else { icon.setAccount(accountID) }
                                }
                            }),
                        label: "Account",
                        help: "The \(source.provider.displayName) account this ring reads")
                }
            }
            SettingsDivider()
            SettingsRow("Window") {
                if let slot {
                    PillPicker(options: RingWindow.allCases.map { ($0, $0.label) }, selection: Binding(
                        get: { source.window },
                        set: { window in editIcon(index) { $0.setWindow(window, slot: slot) } }))
                } else {
                    PillPicker(options: IconSpan.allCases.map { (Optional($0), $0.label) }, selection: Binding(
                        get: { icon.span },
                        set: { span in if let span { editIcon(index) { $0.setSpan(span) } } }))
                }
            }
            .help("Week is the month on Codex plans that have one. Closest follows whichever window is nearer its limit.")
            if groups.count > 1 {
                SettingsDivider()
                SettingsRow("Models") {
                    SettingsMenuPicker(
                        [(nil, "Closest to limit")] + groups.map { ($0, $0) },
                        selection: Binding(
                            get: { source.group.flatMap { groups.contains($0) ? $0 : nil } },
                            set: { group in
                                editIcon(index) { icon in
                                    if let slot { icon.setGroup(group, slot: slot) } else { icon.setGroup(group) }
                                }
                            }),
                        label: "Models",
                        help: "The \(source.provider.displayName) model group this ring reads")
                }
            }
            SettingsDivider()
            SettingsRow("Percentage") {
                SettingsMenuPicker(
                    percentOptions(icon),
                    selection: Binding(
                        get: { icon.percent },
                        set: { percent in editIcon(index) { $0.percent = percent } }),
                    label: "Percentage",
                    help: "The percentage beside this icon")
            }
        }
    }

    /// With one ring, on or off. With two, each ring named by its provider, account, or window.
    private func percentOptions(_ icon: MenuBarIcon) -> [(value: IconPercent, label: String)] {
        guard let inner = icon.inner else { return [(.off, "Off"), (.highest, "On")] }
        let outer = icon.outer
        let names: (String, String) = if outer.provider != inner.provider {
            (outer.provider.displayName, inner.provider.displayName)
        } else if store.settings.accounts(for: outer.provider).count > 1 && outer.accountID != inner.accountID {
            (ringAccountTag(outer) ?? "Closest", ringAccountTag(inner) ?? "Closest")
        } else if outer.window != inner.window {
            (outer.window.label, inner.window.label)
        } else {
            ("Outer", "Inner")
        }
        return [(.off, "Off"), (.highest, "Highest"), (.outer, names.0), (.inner, names.1), (.both, "Both")]
    }
}

private extension Array where Element: Hashable {
    func unique() -> [Element] {
        var seen = Set<Element>()
        return filter { seen.insert($0).inserted }
    }
}

/// A ring (or an icon) of the menu bar layout: the glyph with it lit, its providers, and its window. Hovering offers
/// an × that takes it away.
private struct RingButton: View {
    let glyph: NSImage
    let providers: [ProviderID]
    let tracked: [ProviderID]
    let label: String?
    let selected: Bool
    let help: String
    let onSelect: () -> Void
    let onRemove: (() -> Void)?

    @State private var hoveringChip = false
    @State private var hoveringRemove = false
    @Environment(\.panelRevealed) private var revealed
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var showsRemove: Bool { hoveringChip || hoveringRemove }

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 5) {
                Image(nsImage: glyph).renderingMode(.template).opacity(selected ? 1 : 0.6)
                ForEach(providers) { provider in
                    // A provider that isn't tracked has nothing to draw; its ring stays empty.
                    ProviderLogo(provider: provider, size: 11).opacity(tracked.contains(provider) ? 1 : 0.4)
                }
                if let label { Text(label) }
            }
            .padding(.leading, 6)
            .padding(.trailing, label == nil ? 7 : 9)
            .chip(selected: selected, outlined: true)
        }
        .buttonStyle(.plain)
        .onHover { inside in
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.12)) { hoveringChip = inside }
        }
        .overlay(alignment: .topTrailing) {
            if showsRemove, let onRemove {
                Button(action: onRemove) {
                    Image(systemName: "xmark")
                        .font(.system(size: 6.5, weight: .bold))
                        .foregroundStyle(hoveringRemove ? .primary : .secondary)
                        .frame(width: 14, height: 14)
                        .background(Circle().fill(.regularMaterial))
                        .overlay(Circle().strokeBorder(Theme.fill2, lineWidth: 0.5))
                        .frame(width: 18, height: 18)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .pointingHand()
                .offset(x: 6, y: -6)
                .onHover { inside in
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.12)) { hoveringRemove = inside }
                }
                .help("Remove")
                .accessibilityLabel("Remove")
                .transition(.opacity)
            }
        }
        .onChange(of: revealed) { _, isRevealed in
            if !isRevealed {
                hoveringChip = false
                hoveringRemove = false
            }
        }
        .help(help)
        .accessibilityLabel(help)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityActions {
            if let onRemove { Button("Remove", action: onRemove) }
        }
    }
}

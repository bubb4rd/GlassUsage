import Foundation
import Observation
import ServiceManagement

@Observable
final class AppSettings {
    private let defaults: UserDefaults

    /// Providers whose limits are tracked; each is stored as `provider.<id>.enabled`.
    private var enabled: Set<ProviderID> {
        didSet {
            for provider in ProviderID.allCases {
                defaults.set(enabled.contains(provider), forKey: Keys.enabled(provider))
            }
        }
    }
    /// Configured accounts across all providers. Every provider always keeps at least one account
    /// (seeded with its default CLI login on first launch).
    private(set) var accounts: [ProviderAccount] {
        didSet { defaults.set(Self.encode(accounts), forKey: Keys.accounts) }
    }
    /// Selected account ID per provider in the panel, keyed by `ProviderID.rawValue`.
    private var activeAccounts: [String: String] {
        didSet { defaults.set(activeAccounts, forKey: Keys.activeAccounts) }
    }
    /// Peek at usage by hovering the menu bar icon, in addition to clicking.
    var openOnHover: Bool { didSet { defaults.set(openOnHover, forKey: Keys.hover) } }
    /// What the menu bar draws: its icons, their rings, and their percentages.
    var menuBarLayout: MenuBarLayout { didSet { defaults.set(Self.encode(menuBarLayout), forKey: Keys.menuBarLayout) } }
    /// The layout last made in Settings' ring editor, offered beside the presets so picking one doesn't lose it.
    var customMenuBarLayout: MenuBarLayout? {
        didSet { defaults.set(customMenuBarLayout.flatMap(Self.encode), forKey: Keys.customMenuBarLayout) }
    }
    /// For providers that meter model groups separately (Antigravity), the group the panel opens on, by provider
    /// id. A provider without one opens on the group closest to its limit.
    private var panelGroups: [String: String] { didSet { defaults.set(panelGroups, forKey: Keys.panelGroups) } }
    var refreshMinutes: Int { didSet { defaults.set(refreshMinutes, forKey: Keys.refresh) } }
    /// Show the token-spend block (totals, days, mix, models) below the limits.
    var showSpend: Bool { didSet { defaults.set(showSpend, forKey: Keys.spend) } }
    /// How the spend block draws the days.
    var spendView: SpendView { didSet { defaults.set(spendView.rawValue, forKey: Keys.spendView) } }
    /// How the spend charts tell providers apart: gray steps or a color theme.
    var spendColors: SpendColors { didSet { defaults.set(spendColors.rawValue, forKey: Keys.spendColors) } }
    /// Whether rings, the spend bar, the day chart and list bars are solid or a dot-matrix dither.
    var chartFill: ChartFill { didSet { defaults.set(chartFill.rawValue, forKey: Keys.chartFill) } }
    /// Whether the spend block leads with dollars at API prices or with tokens, and ranks its lists by it.
    var spendUnit: SpendUnit { didSet { defaults.set(spendUnit.rawValue, forKey: Keys.spendUnit) } }
    /// Which lists the spend block offers under its chart; none hides the list.
    var spendLists: Set<SpendBreakdown> {
        didSet { defaults.set(SpendBreakdown.allCases.filter(spendLists.contains).map(\.rawValue), forKey: Keys.spendLists) }
    }
    /// Notify when a tracked limit reaches this level, and again when that window resets.
    var limitAlert: LimitAlertLevel { didSet { defaults.set(limitAlert.rawValue, forKey: Keys.limitAlert) } }
    /// Read project folders macOS guards (Documents, Desktop, Downloads, cloud and external drives), which asks for
    /// access the first time: for their logos, and to count a subfolder or worktree toward its repository.
    /// Folders elsewhere need no permission and are always read.
    var readProtectedFolders: Bool { didSet { defaults.set(readProtectedFolders, forKey: Keys.protectedFolders) } }
    /// The Projects list's offer to turn `readProtectedFolders` on was closed.
    var logoHintDismissed: Bool { didSet { defaults.set(logoHintDismissed, forKey: Keys.logoHintDismissed) } }

    var launchAtLogin: Bool {
        get {
            access(keyPath: \.launchAtLogin)
            return SMAppService.mainApp.status == .enabled
        }
        set {
            withMutation(keyPath: \.launchAtLogin) {
                do {
                    if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                } catch {
                    NSLog("GlassUsage: launch at login change failed: \(error)")
                }
            }
        }
    }

    static let refreshChoices = [2, 5, 10, 15, 30]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let fm = FileManager.default
        // Track every provider whose CLI has been set up on this Mac; Antigravity also through T3 Code.
        let installed: [ProviderID: [String]] = [
            .claude: [URL.homeDirectory.appending(path: ".claude").path],
            .codex: [CodexProvider.authFileURL.path],
            .antigravity: [AntigravityProvider.stateDirectory.path, AntigravityLogs.t3ProfilesDirectory.path],
        ]
        var registered: [String: Any] = [
            Keys.hover: false,
            Keys.spend: true,
            Keys.refresh: 5,
            Keys.protectedFolders: false,
            Keys.logoHintDismissed: false,
            Keys.spendLists: SpendBreakdown.allCases.map(\.rawValue),
        ]
        for (provider, paths) in installed { registered[Keys.enabled(provider)] = paths.contains(where: fm.fileExists) }
        defaults.register(defaults: registered)
        // 1.1 stored the percentage as an on/off switch; carry "off" over.
        if let legacy = defaults.object(forKey: Keys.legacyPercentSwitch) as? Bool {
            if !legacy { defaults.set("off", forKey: Keys.legacyPercent) }
            defaults.removeObject(forKey: Keys.legacyPercentSwitch)
        }
        let enabled = Set(ProviderID.allCases.filter { defaults.bool(forKey: Keys.enabled($0)) })
        self.enabled = enabled
        var storedAccounts = Self.decodeAccounts(defaults.data(forKey: Keys.accounts)) ?? []
        for provider in ProviderID.allCases where !storedAccounts.contains(where: { $0.provider == provider }) {
            storedAccounts.append(.default(for: provider))
        }
        self.accounts = storedAccounts
        self.activeAccounts = defaults.dictionary(forKey: Keys.activeAccounts) as? [String: String] ?? [:]
        openOnHover = defaults.bool(forKey: Keys.hover)
        let panelGroups = defaults.dictionary(forKey: Keys.panelGroups) as? [String: String] ?? [:]
        self.panelGroups = panelGroups
        if let stored = Self.decode(defaults.data(forKey: Keys.menuBarLayout)), !stored.icons.isEmpty {
            menuBarLayout = stored
        } else {
            // Before 1.5 the menu bar drew one provider; draw what it drew. Its settings stay, for an older version.
            let provider = ProviderID(rawValue: defaults.string(forKey: Keys.legacyProvider) ?? "")
                ?? ProviderID.allCases.first(where: enabled.contains) ?? .claude
            let layout = MenuBarLayout.legacy(provider: provider, group: panelGroups[provider.rawValue],
                                              rings: defaults.string(forKey: Keys.legacyRings),
                                              percent: defaults.string(forKey: Keys.legacyPercent))
            menuBarLayout = layout
            defaults.set(Self.encode(layout), forKey: Keys.menuBarLayout)
        }
        customMenuBarLayout = Self.decode(defaults.data(forKey: Keys.customMenuBarLayout))
        refreshMinutes = max(2, defaults.integer(forKey: Keys.refresh))
        showSpend = defaults.bool(forKey: Keys.spend)
        spendView = SpendView(rawValue: defaults.string(forKey: Keys.spendView) ?? "") ?? .ledger
        // Graphite for new installs. A Mac that has run GlassUsage before (its support folder holds the price
        // list and log cache) keeps provider colors, now Catppuccin, which replaced the old brand colors
        // ("providers"). Stored now so the choice holds on later launches.
        let colors: SpendColors
        let storedColors = defaults.string(forKey: Keys.spendColors)
        if let stored = SpendColors(rawValue: storedColors ?? "") {
            colors = stored
        } else {
            let hadProviders = storedColors == "providers" || fm.fileExists(atPath: AppPaths.supportDirectory.path)
            colors = hadProviders ? .catppuccin : .graphite
            defaults.set(colors.rawValue, forKey: Keys.spendColors)
        }
        spendColors = colors
        chartFill = ChartFill(rawValue: defaults.string(forKey: Keys.chartFill) ?? "") ?? .solid
        spendUnit = SpendUnit(rawValue: defaults.string(forKey: Keys.spendUnit) ?? "") ?? .value
        spendLists = Set((defaults.stringArray(forKey: Keys.spendLists) ?? []).compactMap(SpendBreakdown.init))
        limitAlert = LimitAlertLevel(rawValue: defaults.string(forKey: Keys.limitAlert) ?? "") ?? .off
        readProtectedFolders = defaults.bool(forKey: Keys.protectedFolders)
        logoHintDismissed = defaults.bool(forKey: Keys.logoHintDismissed)
    }

    var enabledProviders: [ProviderID] {
        ProviderID.allCases.filter { isEnabled($0) }
    }

    func isEnabled(_ provider: ProviderID) -> Bool {
        enabled.contains(provider)
    }

    func setEnabled(_ provider: ProviderID, _ isOn: Bool) {
        if isOn { enabled.insert(provider) } else { enabled.remove(provider) }
    }

    // MARK: Accounts

    func accounts(for provider: ProviderID) -> [ProviderAccount] {
        let list = accounts.filter { $0.provider == provider }
        return list.isEmpty ? [.default(for: provider)] : list
    }

    func account(id: String) -> ProviderAccount? {
        accounts.first { $0.id == id }
    }

    /// All configured accounts for enabled providers.
    var enabledAccounts: [ProviderAccount] {
        enabledProviders.flatMap { accounts(for: $0) }
    }

    /// Whether any provider has more than one configured account.
    var hasMultipleAccounts: Bool {
        ProviderID.allCases.contains { accounts(for: $0).count > 1 }
    }

    var accountsByProvider: [ProviderID: [ProviderAccount]] {
        Dictionary(uniqueKeysWithValues: ProviderID.allCases.map { ($0, accounts(for: $0)) })
    }

    /// The account currently expanded in the panel for `provider`.
    func activeAccount(for provider: ProviderID) -> ProviderAccount {
        let list = accounts(for: provider)
        if let id = activeAccounts[provider.rawValue], let match = list.first(where: { $0.id == id }) {
            return match
        }
        return list[0]
    }

    func setActiveAccount(_ id: String, for provider: ProviderID) {
        activeAccounts[provider.rawValue] = id
    }

    func addAccount(_ account: ProviderAccount) {
        if !accounts.contains(where: { $0.id == account.id }) {
            accounts.append(account)
        }
        setEnabled(account.provider, true)
    }

    func renameAccount(_ id: String, to label: String) {
        guard let index = accounts.firstIndex(where: { $0.id == id }) else { return }
        accounts[index].label = label.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Removes `id` as long as its provider keeps at least one other account, clearing references to it.
    @discardableResult
    func removeAccount(_ id: String) -> Bool {
        guard let target = accounts.first(where: { $0.id == id }) else { return false }
        let siblings = accounts.filter { $0.provider == target.provider && $0.id != id }
        guard !siblings.isEmpty else { return false }
        accounts.removeAll { $0.id == id }
        if activeAccounts[target.provider.rawValue] == id {
            activeAccounts[target.provider.rawValue] = siblings[0].id
        }
        // Any menu bar ring pointing at the removed account (or any explicit account once only one remains)
        // falls back to "Closest to limit" so layouts still match single-account presets.
        let clearAllForProvider = siblings.count == 1 ? target.provider : nil
        if let cleared = Self.clearingAccount(id, providerToClear: clearAllForProvider, in: menuBarLayout) {
            menuBarLayout = cleared
        }
        if let custom = customMenuBarLayout,
           let cleared = Self.clearingAccount(id, providerToClear: clearAllForProvider, in: custom) {
            customMenuBarLayout = cleared
        }
        return true
    }

    private static func clearingAccount(_ id: String, providerToClear: ProviderID? = nil, in layout: MenuBarLayout) -> MenuBarLayout? {
        func shouldClear(_ ring: RingSource) -> Bool {
            ring.accountID == id || (providerToClear == ring.provider && ring.accountID != nil)
        }
        var updated = layout
        var changed = false
        for i in updated.icons.indices {
            if shouldClear(updated.icons[i].outer) { updated.icons[i].outer.accountID = nil; changed = true }
            if let inner = updated.icons[i].inner, shouldClear(inner) { updated.icons[i].inner?.accountID = nil; changed = true }
        }
        return changed ? updated : nil
    }

    /// The model group the panel opens on for `provider`.
    func panelGroup(for provider: ProviderID) -> String? {
        panelGroups[provider.rawValue]
    }

    /// Nil goes back to opening on the group closest to its limit.
    func setPanelGroup(_ group: String?, for provider: ProviderID) {
        panelGroups[provider.rawValue] = group
    }

    /// Tracked providers in the order the menu bar shows them, then the rest: the panel's order.
    var panelProviders: [ProviderID] { menuBarLayout.ordered(enabledProviders) }

    /// An edit made in Settings' ring editor; the result is also kept as the custom layout.
    func editMenuBarLayout(_ edit: (inout MenuBarLayout) -> Void) {
        var layout = menuBarLayout
        edit(&layout)
        guard layout != menuBarLayout else { return }
        menuBarLayout = layout
        customMenuBarLayout = layout
    }

    /// `spendLists` in tab order.
    var shownSpendLists: [SpendBreakdown] { SpendBreakdown.allCases.filter(spendLists.contains) }

    private static func encode<T: Encodable>(_ value: T) -> Data? { try? JSONEncoder().encode(value) }

    private static func decode(_ data: Data?) -> MenuBarLayout? {
        data.flatMap { try? JSONDecoder().decode(MenuBarLayout.self, from: $0) }
    }

    private struct LossyDecodable<Value: Decodable>: Decodable {
        let value: Value?
        init(from decoder: Decoder) { value = try? Value(from: decoder) }
    }

    private static func decodeAccounts(_ data: Data?) -> [ProviderAccount]? {
        data.flatMap { try? JSONDecoder().decode([LossyDecodable<ProviderAccount>].self, from: $0).compactMap(\.value) }
    }

    private enum Keys {
        static func enabled(_ provider: ProviderID) -> String { "provider.\(provider.rawValue).enabled" }
        static let accounts = "providerAccounts"
        static let activeAccounts = "activeAccounts"
        static let hover = "openOnHover"
        static let menuBarLayout = "menuBarLayout"
        static let customMenuBarLayout = "customMenuBarLayout"
        /// 1.4's menu bar settings, read once to carry them over and left in place.
        static let legacyProvider = "menuBarProvider"
        static let legacyRings = "menuBarRings"
        static let legacyPercent = "menuBarPercent"
        static let legacyPercentSwitch = "showPercentInMenuBar"
        static let spend = "showSpend"
        static let spendView = "spendView"
        static let spendColors = "spendColors"
        static let chartFill = "chartFill"
        static let spendUnit = "spendUnit"
        static let spendLists = "spendLists"
        /// Named for 1.4, where the group picked for the menu bar was also the one the panel opened on.
        static let panelGroups = "menuBarGroups"
        static let refresh = "refreshMinutes"
        static let limitAlert = "limitAlert"
        /// Named for the setting's first use, project logos; kept so the choice carries over.
        static let protectedFolders = "logosFromProtectedFolders"
        static let logoHintDismissed = "logoHintDismissed"
    }
}

/// The share of a limit that triggers a notification, at the ring color bands, or no notifications.
enum LimitAlertLevel: String, CaseIterable {
    case off, half = "50", threeQuarters = "75", nearlyFull = "90"

    var threshold: Double? { Double(rawValue) }
    var label: String { threshold.map { "\(Int($0))%" } ?? "Off" }
}

/// Ledger: one bar per day. Calendar: weeks by weekday, shaded by each day's figure, with weekly totals.
enum SpendView: String, CaseIterable {
    case ledger, calendar

    var label: String {
        switch self {
        case .ledger: "Ledger"
        case .calendar: "Calendar"
        }
    }

    var symbol: String {
        switch self {
        case .ledger: "chart.bar.fill"
        case .calendar: "square.grid.3x3.fill"
        }
    }
}

/// How the spend charts tell providers apart. Graphite: gray steps, so color on the panel only marks limits.
/// The rest give each provider its own color: Catppuccin's pastels, Neon's bright colors set far apart for the
/// dither, Pantone's colors of the year, Memphis' 80s Milano brights, Matisse's paper cut-outs, and Acid's rave.
enum SpendColors: String, CaseIterable {
    case graphite, catppuccin, neon, pantone, memphis, matisse, acid

    var label: String {
        switch self {
        case .graphite: "Graphite"
        case .catppuccin: "Catppuccin"
        case .neon: "Neon"
        case .pantone: "Pantone"
        case .memphis: "Memphis"
        case .matisse: "Matisse"
        case .acid: "Acid"
        }
    }
}

/// Solid: flat fills. Dither: square cells lit in an ordered dither, densest along edges, with a glow in dark mode.
enum ChartFill: String, CaseIterable {
    case solid, dither

    var label: String {
        switch self {
        case .solid: "Solid"
        case .dither: "Dither"
        }
    }
}

import AppKit
import Network
import Observation

@Observable
final class UsageStore {
    /// Latest reading and error per `ProviderAccount.id`.
    private(set) var states: [String: ProviderState] = [:]
    private(set) var isRefreshing = false
    private(set) var lastRefresh: Date?
    /// Token and spend reports from local agent logs.
    private(set) var localReports: [ProviderID: LocalUsageReport] = [:]
    private(set) var localReportsVersion = 0
    private(set) var isScanningLogs = false
    /// Accounts whose CLI sign-in flow is currently open in the browser/Terminal.
    private(set) var signingInAccountIDs: Set<String> = []
    /// Last sign-in failure message per account ID, shown inline in Settings.
    private(set) var signInErrors: [String: String] = [:]

    let settings: AppSettings
    /// Near-limit and reset notifications for tracked providers.
    let alerts = LimitAlerts()

    private var loop: Task<Void, Never>?
    /// Accounts the usage service rate limited: when to ask again, and how many limits in a row.
    @ObservationIgnored private var backoff: [String: (until: Date, strikes: Int)] = [:]
    @ObservationIgnored private var signInTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var wakeObserver: NSObjectProtocol?
    @ObservationIgnored private let pathMonitor = NWPathMonitor()
    @ObservationIgnored private let pathQueue = DispatchQueue(label: "glassusage.network", qos: .utility)
    @ObservationIgnored private var isOnline: Bool?
    @ObservationIgnored private var summaryCache: (
        version: Int, providers: [ProviderID], range: SpendRange, unit: SpendUnit, cachedAt: Date, summary: SpendSummary
    )?
    private static let snapshotsKey = "lastSnapshots"

    init(settings: AppSettings) {
        self.settings = settings
        restoreSnapshots()
        observeScanTriggers()
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            // Readings from before the sleep are stale; give the network a moment to come back first.
            MainActor.assumeIsolated { self?.start(after: .seconds(5)) }
        }
        // Waking often beats the network back by more than those 5 s; refresh again once it's up, rather than
        // leaving the failed readings until the next interval. Run the monitor off the main queue and only hop
        // to MainActor on actual status transitions.
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            Task { @MainActor [weak self] in
                guard let self else { return }
                let wasOffline = self.isOnline == false
                self.isOnline = online
                if online, wasOffline { self.start(after: .seconds(2)) }
            }
        }
        pathMonitor.start(queue: pathQueue)
    }

    func state(forAccount accountID: String) -> ProviderState {
        states[accountID] ?? ProviderState()
    }

    func state(for provider: ProviderID) -> ProviderState {
        state(forAccount: settings.activeAccount(for: provider).id)
    }

    /// Memoized `SpendSummary` for the current `localReports`, invalidated only when reports change,
    /// inputs change, or the calendar day rolls over.
    func spendSummary(providers: [ProviderID], range: SpendRange, unit: SpendUnit) -> SpendSummary {
        let version = localReportsVersion
        if let cache = summaryCache,
           cache.version == version,
           cache.providers == providers,
           cache.range == range,
           cache.unit == unit,
           Calendar.current.isDateInToday(cache.cachedAt) {
            return cache.summary
        }
        let summary = SpendSummary(reports: providers.compactMap { localReports[$0] }, range: range, unit: unit)
        summaryCache = (version, providers, range, unit, .now, summary)
        return summary
    }

    /// Turning on `readProtectedFolders` can merge projects in Documents into their repositories, and turning on
    /// `showSpend` needs logs immediately when they were skipped while Spend was hidden.
    private func observeScanTriggers() {
        let wasShowingSpend = settings.showSpend
        let wasReadingProtected = settings.readProtectedFolders
        withObservationTracking {
            _ = settings.readProtectedFolders
            _ = settings.showSpend
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                let nowShowingSpend = self.settings.showSpend
                let nowReadingProtected = self.settings.readProtectedFolders
                self.observeScanTriggers()
                if nowShowingSpend && (!wasShowingSpend || nowReadingProtected != wasReadingProtected) {
                    await self.scanLocalLogs()
                }
            }
        }
    }

    /// `layout` (by default the menu bar's) as drawn from the latest readings. A provider that isn't tracked has
    /// no reading to give, so its rings draw empty.
    func menuBarIcons(_ layout: MenuBarLayout? = nil, now: Date = .now) -> [ResolvedIcon] {
        (layout ?? settings.menuBarLayout).resolve(now: now) { ring in
            guard settings.isEnabled(ring.provider) else { return (nil, nil) }
            let list = settings.accounts(for: ring.provider)
            if list.count <= 1 {
                return (state(forAccount: list[0].id), nil)
            }
            if let explicit = ring.accountID, let match = list.first(where: { $0.id == explicit }) {
                return (state(forAccount: match.id), match.displayLabel)
            }
            // No specific account pinned: follow whichever account is closest to its limit.
            let best = list.max { a, b in
                let aPct = state(forAccount: a.id).snapshot?.current(at: now)
                    .menuBarReading(preferring: ring.group).mostConstrained?.percent ?? -1
                let bPct = state(forAccount: b.id).snapshot?.current(at: now)
                    .menuBarReading(preferring: ring.group).mostConstrained?.percent ?? -1
                return aPct < bPct
            }
            let chosen: ProviderAccount
            if let best, state(forAccount: best.id).snapshot != nil {
                chosen = best
            } else {
                chosen = settings.activeAccount(for: ring.provider)
            }
            return (state(forAccount: chosen.id), chosen.displayLabel)
        }
    }

    /// (Re)starts the refresh loop: a refresh now (or after `delay`), then one per refresh interval.
    func start(after delay: Duration = .zero) {
        loop?.cancel()
        loop = Task { [weak self] in
            try? await Task.sleep(for: delay)
            while !Task.isCancelled {
                guard let self else { return }
                // Its own task, so restarting the loop (wake, a new interval) doesn't cancel a refresh mid-request
                // and show its providers as failed.
                await Task { await self.refresh() }.value
                try? await Task.sleep(for: .seconds(self.nextRefreshDelay()))
            }
        }
    }

    /// The refresh interval, cut short so a fresh reading lands just after a window resets.
    private func nextRefreshDelay(now: Date = .now) -> TimeInterval {
        let interval = TimeInterval(settings.refreshMinutes * 60)
        let reset = settings.enabledAccounts.compactMap { states[$0.id]?.snapshot?.nextReset(after: now) }.min()
        guard let reset else { return interval }
        return min(interval, max(reset.timeIntervalSince(now) + 5, 30))
    }

    /// Refresh unless data is younger than `maxAge`.
    func refreshIfStale(maxAge: TimeInterval = 60) {
        guard !isRefreshing else { return }
        if let lastRefresh, Date.now.timeIntervalSince(lastRefresh) < maxAge { return }
        Task { await refresh() }
    }

    func refresh() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer {
            isRefreshing = false
            lastRefresh = .now
        }
        // Log scanning is independent of the network; skip it entirely while Spend is turned off.
        if settings.showSpend {
            Task { await scanLocalLogs() }
        }
        let now = Date.now
        let accounts = settings.enabledAccounts
        await withTaskGroup(of: (ProviderAccount, Result<ProviderSnapshot, ProviderError>).self) { group in
            // A rate-limited account keeps its reading and error until its backoff ends, even on ⌘R.
            for account in accounts where (backoff[account.id]?.until ?? .distantPast) <= now {
                states[account.id, default: ProviderState()].isLoading = true
                group.addTask { (account, await Self.fetch(account)) }
            }
            for await (account, result) in group {
                apply(result, for: account, now: now)
            }
        }
        persistSnapshots()
    }

    /// Fetches a single account immediately (after linking a profile or completing sign-in).
    func refresh(account: ProviderAccount) async {
        let now = Date.now
        states[account.id, default: ProviderState()].isLoading = true
        let result = await Self.fetch(account)
        apply(result, for: account, now: now)
        persistSnapshots()
    }

    private func apply(_ result: Result<ProviderSnapshot, ProviderError>, for account: ProviderAccount, now: Date) {
        // Ignore late results if the account was removed while the fetch was in flight.
        guard let current = settings.account(id: account.id) else { return }
        var state = states[account.id, default: ProviderState()]
        state.isLoading = false
        switch result {
        case .success(var snapshot):
            snapshot.accountID = account.id
            state.snapshot = snapshot
            state.error = nil
            backoff[account.id] = nil
            let accountLabel = settings.accounts(for: current.provider).count > 1 ? current.displayLabel : nil
            alerts.check(snapshot, accountLabel: accountLabel, level: settings.limitAlert)
        case .failure(.rateLimited(let until)):
            // The service's Retry-After when it sends one, else 5, 10, 20… minutes, at most an hour.
            let strikes = (backoff[account.id]?.strikes ?? 0) + 1
            let fallback = now.addingTimeInterval(min(300 * pow(2, Double(strikes - 1)), 3600))
            let retryAt = min(until ?? fallback, now.addingTimeInterval(3600))
            backoff[account.id] = (retryAt, strikes)
            state.error = .rateLimited(until: retryAt)
        case .failure(let error):
            // Keep the last good reading on screen; its timestamp shows its age.
            state.error = error
            if error.isNotConnected { state.snapshot = nil }
        }
        states[account.id] = state
    }

    // MARK: Account management & sign-in

    /// Creates a GlassUsage-managed isolated profile and starts the provider's CLI OAuth sign-in flow.
    @discardableResult
    func addManagedAccount(provider: ProviderID, label: String) -> ProviderAccount {
        let token = String(UUID().uuidString.prefix(8)).lowercased()
        let account = ProviderAccount(
            id: "\(provider.rawValue)-\(token)",
            provider: provider,
            label: label.trimmingCharacters(in: .whitespacesAndNewlines),
            source: .managed(token)
        )
        settings.addAccount(account)
        startSignIn(for: account)
        return account
    }

    /// Links an existing local CLI or ADE profile directory and fetches its limits immediately.
    /// If the directory is already linked for `provider`, refreshes and returns the existing account.
    @discardableResult
    func addLinkedAccount(provider: ProviderID, label: String, path: String) -> ProviderAccount {
        let expanded = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL.path
        if let existing = settings.accounts(for: provider).first(where: { $0.normalizedDirectoryPath == expanded }) {
            settings.setEnabled(provider, true)
            Task { await refresh(account: existing) }
            return existing
        }
        let token = String(UUID().uuidString.prefix(8)).lowercased()
        let account = ProviderAccount(
            id: "\(provider.rawValue)-\(token)",
            provider: provider,
            label: label.trimmingCharacters(in: .whitespacesAndNewlines),
            source: .profileDirectory(expanded)
        )
        settings.addAccount(account)
        Task {
            await refresh(account: account)
            if settings.showSpend { await scanLocalLogs() }
        }
        return account
    }

    /// Launches the provider's CLI sign-in flow for `account` (survives closing the panel).
    func startSignIn(for account: ProviderAccount) {
        guard let profileDir = account.profileDirectoryURL else { return }
        cancelSignIn(for: account.id)
        signInErrors[account.id] = nil
        signingInAccountIDs.insert(account.id)
        signInTasks[account.id] = Task { [weak self] in
            let outcome = await Self.runSignIn(account: account, profileDirectory: profileDir)
            guard let self, !Task.isCancelled else { return }
            self.signingInAccountIDs.remove(account.id)
            self.signInTasks[account.id] = nil
            guard self.settings.account(id: account.id) != nil else { return }
            switch outcome {
            case .success:
                self.signInErrors[account.id] = nil
                await self.refresh(account: account)
                if self.settings.showSpend { await self.scanLocalLogs() }
            case .failure(let error):
                self.signInErrors[account.id] = error.errorDescription ?? error.localizedDescription
            }
        }
    }

    func cancelSignIn(for accountID: String) {
        signInTasks[accountID]?.cancel()
        signInTasks[accountID] = nil
        signingInAccountIDs.remove(accountID)
    }

    func removeAccount(_ account: ProviderAccount) {
        guard settings.removeAccount(account.id) else { return }
        cancelSignIn(for: account.id)
        signInErrors[account.id] = nil
        states[account.id] = nil
        backoff[account.id] = nil
        alerts.clearPending(accountID: account.id)
        if account.isManaged, let dir = account.profileDirectoryURL {
            Task.detached(priority: .utility) {
                try? FileManager.default.removeItem(at: dir)
            }
        }
        persistSnapshots()
        if settings.showSpend {
            Task { await scanLocalLogs() }
        }
    }

    func scanLocalLogs() async {
        guard !isScanningLogs else { return }
        isScanningLogs = true
        defer { isScanningLogs = false }
        var readProtected: Bool
        var accounts: [ProviderAccount]
        repeat {
            readProtected = settings.readProtectedFolders
            accounts = settings.enabledAccounts
            let updated = await LocalUsageScanner.shared.scan(
                readProtectedFolders: readProtected,
                accounts: accounts,
                onPricingRefresh: { [weak self] in
                    Task { @MainActor [weak self] in
                        guard let self, self.settings.showSpend else { return }
                        await self.scanLocalLogs()
                    }
                })
            if updated != localReports {
                localReports = updated
                localReportsVersion += 1
            }
        } while readProtected != settings.readProtectedFolders || accounts != settings.enabledAccounts
    }

    @concurrent
    private nonisolated static func fetch(_ account: ProviderAccount) async -> Result<ProviderSnapshot, ProviderError> {
        do {
            switch account.provider {
            case .claude: return .success(try await ClaudeProvider.fetch(account: account))
            case .codex: return .success(try await CodexProvider.fetch(account: account))
            case .antigravity: return .success(try await AntigravityProvider.fetch(account: account))
            case .muse: return .success(try await MuseProvider.fetch(account: account))
            }
        } catch let error as ProviderError {
            return .failure(error)
        } catch let error as URLError {
            return .failure(.network(error.code == .notConnectedToInternet ? "You're offline." : error.localizedDescription))
        } catch {
            return .failure(.network(error.localizedDescription))
        }
    }

    @concurrent
    private nonisolated static func runSignIn(account: ProviderAccount, profileDirectory: URL) async -> Result<Void, ProviderError> {
        do {
            switch account.provider {
            case .claude: try await ClaudeProvider.signIn(profileDirectory: profileDirectory)
            case .codex: try await CodexProvider.signIn(profileDirectory: profileDirectory)
            case .antigravity: try await AntigravityProvider.signIn(profileDirectory: profileDirectory, account: account)
            case .muse: try await MuseProvider.signIn(profileDirectory: profileDirectory)
            }
            return .success(())
        } catch let error as ProviderError {
            return .failure(error)
        } catch {
            return .failure(.commandFailed(error.localizedDescription))
        }
    }

    private func persistSnapshots() {
        let snapshots = states.values.compactMap(\.snapshot)
        if let data = try? JSONEncoder().encode(snapshots) {
            UserDefaults.standard.set(data, forKey: Self.snapshotsKey)
        }
    }

    private func restoreSnapshots() {
        guard let data = UserDefaults.standard.data(forKey: Self.snapshotsKey),
              let snapshots = try? JSONDecoder().decode([ProviderSnapshot].self, from: data) else { return }
        for snapshot in snapshots {
            states[snapshot.resolvedAccountID] = ProviderState(snapshot: snapshot)
        }
    }
}

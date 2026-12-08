import AppKit
import SwiftUI

/// Multi-account management inside Settings' Limits card: stays a single compact row until the user adds
/// another account, then shows each provider's accounts with inline rename, CLI sign-in, folder linking,
/// and one-click discovery of existing local CLI / T3 Code profiles.
struct AccountsSection<Trailing: View>: View {
    let store: UsageStore
    @Binding var isModalOpen: Bool
    @ViewBuilder let trailingCell: () -> Trailing

    @State private var addingAccount = false
    @State private var addProvider: ProviderID = .claude
    @State private var newAccountLabel = ""
    @State private var renamingAccountID: String?
    @State private var renameDraft = ""
    @State private var discoveredProfiles: [ProfileDiscovery.Candidate] = []
    @State private var discoveryGeneration = 0
    @State private var statusMessage: String?
    @FocusState private var addFieldFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let settings = store.settings
        let hasMultiple = settings.hasMultipleAccounts
        let showingRows = hasMultiple || addingAccount || !store.signingInAccountIDs.isEmpty

        SettingsSplitRow {
            HStack(spacing: 6) {
                Text("Accounts")
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button {
                    withAnimation(reduceMotion ? nil : UsagePanelView.resize) {
                        addingAccount.toggle()
                        if addingAccount {
                            addProvider = settings.enabledProviders.first ?? .claude
                            newAccountLabel = ""
                            statusMessage = nil
                        } else {
                            renamingAccountID = nil
                            statusMessage = nil
                        }
                    }
                    if addingAccount {
                        discoveryGeneration += 1
                        addFieldFocused = true
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: addingAccount ? "checkmark" : "plus")
                            .font(.system(size: 9.5, weight: .semibold))
                        Text(addingAccount ? "Done" : "Add")
                    }
                    .padding(.horizontal, 8)
                    .chip(selected: addingAccount)
                }
                .buttonStyle(.plain)
                .help(addingAccount ? "Close account editor" : "Add another account via sign-in or a local CLI profile folder")
                .accessibilityLabel(addingAccount ? "Done editing accounts" : "Add account")
            }
            .padding(.horizontal, 12)
            .frame(height: 34)
        } trailing: {
            trailingCell()
        }

        if showingRows {
            let visibleAccounts = accountsToList
            if !visibleAccounts.isEmpty {
                SettingsDivider(inset: 0)
                VStack(spacing: 2) {
                    ForEach(visibleAccounts) { account in
                        accountRow(account, canRemove: settings.accounts(for: account.provider).count > 1)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 8)
            }
        }

        if addingAccount {
            addAccountComposer
                .task(id: discoveryGeneration) {
                    let existing = store.settings.accounts
                    let found = await Task.detached(priority: .userInitiated) {
                        ProfileDiscovery.discover(existing: existing)
                    }.value
                    guard !Task.isCancelled else { return }
                    withAnimation(reduceMotion ? nil : UsagePanelView.resize) {
                        discoveredProfiles = found
                    }
                }
        }
    }

    /// Lists accounts for every provider that has multiple accounts (or all enabled providers while adding, so
    /// the user can also name their default account right alongside a newly added one).
    private var accountsToList: [ProviderAccount] {
        let settings = store.settings
        return ProviderID.allCases.flatMap { provider -> [ProviderAccount] in
            let list = settings.accounts(for: provider)
            let showProvider = list.count > 1
                || list.contains { store.signingInAccountIDs.contains($0.id) }
                || (addingAccount && settings.isEnabled(provider))
            return showProvider ? list : []
        }
    }

    @ViewBuilder
    private func accountRow(_ account: ProviderAccount, canRemove: Bool) -> some View {
        let isSigningIn = store.signingInAccountIDs.contains(account.id)
        let state = store.state(forAccount: account.id)
        let signInError = store.signInErrors[account.id]
        let isRenaming = renamingAccountID == account.id

        AccountRowView(
            account: account,
            state: state,
            isSigningIn: isSigningIn,
            signInError: signInError,
            isRenaming: isRenaming,
            renameText: $renameDraft,
            canRemove: canRemove,
            onBeginRename: {
                renameDraft = account.label.isEmpty ? account.displayLabel : account.label
                renamingAccountID = account.id
            },
            onCommitRename: {
                store.settings.renameAccount(account.id, to: renameDraft)
                renamingAccountID = nil
            },
            onCancelRename: {
                renamingAccountID = nil
            },
            onSignIn: { store.startSignIn(for: account) },
            onCancelSignIn: { store.cancelSignIn(for: account.id) },
            onRemove: {
                withAnimation(reduceMotion ? nil : UsagePanelView.resize) {
                    if renamingAccountID == account.id { renamingAccountID = nil }
                    store.removeAccount(account)
                }
                if addingAccount { discoveryGeneration += 1 }
            }
        )
    }

    @ViewBuilder
    private var addAccountComposer: some View {
        let relevantDiscovered = discoveredProfiles
        VStack(alignment: .leading, spacing: 8) {
            Rectangle().fill(Theme.hair).frame(height: 0.5)
                .accessibilityHidden(true)

            // Provider picker
            HStack(spacing: 4) {
                ForEach(ProviderID.allCases) { provider in
                    let selected = provider == addProvider
                    Button {
                        addProvider = provider
                    } label: {
                        HStack(spacing: 4) {
                            ProviderLogo(provider: provider, size: 12).opacity(selected ? 1 : 0.55)
                            if selected {
                                Text(provider.displayName).lineLimit(1)
                            }
                        }
                        .padding(.horizontal, selected ? 8 : 7)
                        .chip(selected: selected, outlined: true)
                    }
                    .buttonStyle(.plain)
                    .help(provider.displayName)
                    .accessibilityLabel(provider.displayName)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
                Spacer(minLength: 0)
            }

            // Label + actions
            HStack(spacing: 6) {
                TextField("Label (e.g. Work)", text: $newAccountLabel)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11.5))
                    .padding(.horizontal, 8)
                    .frame(height: 26)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Theme.fill2))
                    .focused($addFieldFocused)
                    .onAppear { addFieldFocused = true }
                    .onSubmit { signInNewAccount() }
                    .onExitCommand { closeComposer() }

                Button(action: signInNewAccount) {
                    HStack(spacing: 4) {
                        Image(systemName: "person.badge.plus").font(.system(size: 10, weight: .semibold))
                        Text("Sign in")
                    }
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 9)
                    .frame(height: 26)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Theme.fill2))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.22), lineWidth: 0.75))
                    .contentShape(RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .pointingHand()
                .fixedSize()
                .help("Create an isolated \(addProvider.displayName) profile and sign in through its CLI")

                Button(action: pickProfileFolder) {
                    Image(systemName: "folder")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 26)
                        .background(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.fill2, lineWidth: 0.75))
                        .contentShape(RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .pointingHand()
                .help("Link an existing local \(addProvider.displayName) CLI profile folder")
                .accessibilityLabel("Link profile folder")
            }

            if let statusMessage {
                Text(statusMessage)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .transition(.opacity)
                    .task(id: statusMessage) {
                        try? await Task.sleep(for: .seconds(2.5))
                        guard !Task.isCancelled else { return }
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                            self.statusMessage = nil
                        }
                    }
            }

            // One-click import for discovered local CLI / T3 Code profiles
            if !relevantDiscovered.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Found on this Mac")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.tertiary)
                    FlowLayout(spacing: 5) {
                        ForEach(relevantDiscovered) { candidate in
                            Button {
                                withAnimation(reduceMotion ? nil : UsagePanelView.resize) {
                                    store.addLinkedAccount(provider: candidate.provider, label: candidate.label, path: candidate.path)
                                    discoveredProfiles.removeAll { $0.id == candidate.id }
                                }
                                discoveryGeneration += 1
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "plus").font(.system(size: 8.5, weight: .bold)).foregroundStyle(.secondary)
                                    ProviderLogo(provider: candidate.provider, size: 11)
                                    Text(candidate.label)
                                    Text("· \(candidate.origin)").foregroundStyle(.tertiary)
                                }
                                .padding(.horizontal, 8)
                                .chip(selected: false)
                            }
                            .buttonStyle(.plain)
                            .help("Link \(candidate.provider.displayName) profile at \(ProviderAccount.abbreviatingHome(candidate.path))")
                            .accessibilityLabel("Link \(candidate.provider.displayName) \(candidate.label) from \(candidate.origin)")
                        }
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 10)
    }

    private func closeComposer() {
        withAnimation(reduceMotion ? nil : UsagePanelView.resize) {
            addingAccount = false
            renamingAccountID = nil
            statusMessage = nil
        }
    }

    private func signInNewAccount() {
        let fallback = nextDefaultLabel(for: addProvider)
        let label = newAccountLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        withAnimation(reduceMotion ? nil : UsagePanelView.resize) {
            store.addManagedAccount(provider: addProvider, label: label.isEmpty ? fallback : label)
            newAccountLabel = ""
            statusMessage = nil
        }
    }

    private func pickProfileFolder() {
        let provider = addProvider
        let customLabel = newAccountLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        isModalOpen = true
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.title = "Choose \(provider.displayName) profile folder"
        panel.prompt = "Link"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.directoryURL = URL.homeDirectory
        panel.begin { response in
            Task { @MainActor in
                isModalOpen = false
                guard response == .OK, let url = panel.url else { return }
                let normalized = URL(fileURLWithPath: url.path).standardizedFileURL.path
                let alreadyLinked = store.settings.accounts(for: provider).contains { $0.normalizedDirectoryPath == normalized }
                let label = customLabel.isEmpty ? ProviderAccount.folderLabel(for: url.path) : customLabel
                withAnimation(reduceMotion ? nil : UsagePanelView.resize) {
                    store.addLinkedAccount(provider: provider, label: label, path: url.path)
                    newAccountLabel = ""
                    statusMessage = alreadyLinked ? "Already linked — refreshed." : nil
                }
                discoveryGeneration += 1
            }
        }
    }

    private func nextDefaultLabel(for provider: ProviderID) -> String {
        let existing = Set(store.settings.accounts(for: provider).map(\.displayLabel))
        var number = existing.count + 1
        while existing.contains("Account \(number)") { number += 1 }
        return "Account \(number)"
    }
}

private struct AccountRowView: View {
    let account: ProviderAccount
    let state: ProviderState
    let isSigningIn: Bool
    let signInError: String?
    let isRenaming: Bool
    @Binding var renameText: String
    let canRemove: Bool
    let onBeginRename: () -> Void
    let onCommitRename: () -> Void
    let onCancelRename: () -> Void
    let onSignIn: () -> Void
    let onCancelSignIn: () -> Void
    let onRemove: () -> Void

    @State private var hovering = false
    @State private var confirmingRemove = false
    @FocusState private var renameFocused: Bool
    @Environment(\.panelRevealed) private var revealed
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 6) {
            ProviderLogo(provider: account.provider, size: 12)
            if isRenaming {
                TextField("Name", text: $renameText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11.5))
                    .padding(.horizontal, 6)
                    .frame(height: 22)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Theme.fill2))
                    .focused($renameFocused)
                    .onSubmit(onCommitRename)
                    .onExitCommand(perform: onCancelRename)
                    .onAppear { renameFocused = true }
                Button(action: onCommitRename) {
                    Image(systemName: "checkmark").font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(Theme.good)
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .pointingHand()
                .help("Save name")
                .accessibilityLabel("Save name")
                Button(action: onCancelRename) {
                    Image(systemName: "xmark").font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .pointingHand()
                .help("Cancel")
                .accessibilityLabel("Cancel rename")
            } else if confirmingRemove {
                Text("Remove \(account.displayLabel)?")
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button {
                    confirmingRemove = false
                    onRemove()
                } label: {
                    Text("Remove")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 7)
                        .frame(height: 20)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Theme.critical))
                        .contentShape(RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .pointingHand()
                .help("Delete this isolated profile and sign out")
                Button {
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.12)) { confirmingRemove = false }
                } label: {
                    Text("Cancel")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5)
                        .frame(height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .pointingHand()
            } else {
                Text(account.displayLabel)
                    .font(.system(size: 11.5, weight: .medium))
                    .lineLimit(1)
                Text(subtitle)
                    .font(.system(size: 10.5))
                    .foregroundStyle(hasWarning ? AnyShapeStyle(Theme.warning) : AnyShapeStyle(.tertiary))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                if isSigningIn {
                    ProgressView().controlSize(.mini).scaleEffect(0.75)
                    Button("Cancel", action: onCancelSignIn)
                        .buttonStyle(.plain)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .pointingHand()
                } else {
                    if needsSignIn {
                        Button("Sign in", action: onSignIn)
                            .buttonStyle(.plain)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 7)
                            .frame(height: 20)
                            .background(RoundedRectangle(cornerRadius: 6).fill(Theme.fill2))
                            .pointingHand()
                    }
                    if hovering {
                        Button(action: onBeginRename) {
                            Image(systemName: "pencil")
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                                .frame(width: 20, height: 20)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .pointingHand()
                        .help("Rename account")
                        .accessibilityLabel("Rename \(account.displayLabel)")
                        if canRemove {
                            Button {
                                if account.isManaged {
                                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.12)) {
                                        confirmingRemove = true
                                    }
                                } else {
                                    onRemove()
                                }
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 20, height: 20)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .pointingHand()
                            .help(account.isManaged
                                ? "Remove \(account.displayLabel)"
                                : "Unlink \(account.displayLabel) (files stay on disk)")
                            .accessibilityLabel(account.isManaged
                                ? "Remove \(account.displayLabel)"
                                : "Unlink \(account.displayLabel)")
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 6)
        .frame(height: 28)
        .background(RoundedRectangle(cornerRadius: 7).fill(hovering || confirmingRemove ? Theme.fill1 : .clear))
        .contentShape(RoundedRectangle(cornerRadius: 7))
        .onHover { hovering = $0 }
        .onChange(of: isRenaming) { _, renaming in
            if renaming {
                confirmingRemove = false
                renameFocused = true
            }
        }
        .onChange(of: revealed) { _, isRevealed in
            if !isRevealed {
                hovering = false
                confirmingRemove = false
            }
        }
        .help(rowTooltip)
        .accessibilityActions {
            if !isSigningIn && !isRenaming {
                Button("Rename", action: onBeginRename)
                if needsSignIn { Button("Sign in", action: onSignIn) }
                if canRemove {
                    Button(account.isManaged ? "Remove" : "Unlink") {
                        if account.isManaged {
                            confirmingRemove = true
                        } else {
                            onRemove()
                        }
                    }
                }
            }
        }
    }

    private var needsSignIn: Bool {
        guard account.isManaged, !state.isLoading else { return false }
        if state.snapshot == nil { return true }
        if case .unauthorized = state.error { return true }
        return false
    }

    private var hasWarning: Bool {
        signInError != nil || (state.snapshot == nil && state.error != nil && !isSigningIn && !state.isLoading)
    }

    private var subtitle: String {
        if isSigningIn { return "Signing in…" }
        if signInError != nil { return "Sign-in failed" }
        if state.isLoading, state.snapshot == nil { return "Checking…" }
        if let plan = state.snapshot?.plan { return plan }
        if let email = state.snapshot?.accountEmail { return email }
        if let error = state.error, state.snapshot == nil {
            return error.isNotConnected ? "Not signed in" : "Unreachable"
        }
        return account.sourceSummary
    }

    private var rowTooltip: String {
        if let signInError { return signInError }
        var parts = ["\(account.provider.displayName) · \(account.displayLabel)"]
        if let email = state.snapshot?.accountEmail { parts.append(email) }
        parts.append(account.sourceSummary)
        if let err = state.error?.errorDescription, state.snapshot == nil { parts.append(err) }
        return parts.joined(separator: " — ")
    }
}

import SwiftUI
import SwiftData
import Combine

private struct AccountStoreReplacementPreflight: Equatable {
    let userID: UUID
    let storeIdentity: LocalStoreIdentity
}

private enum AccountStoreReplacementPreflightError: Error {
    case authenticationUnavailable
    case shopUnavailable
    case contextChanged
}


/// Sanitized values captured from the failed local opening path. This is not a
/// model container, catalog snapshot, or an authority to repair local storage.
struct SafeLocalCatalogFailure {
    let code: String
    let appVersion: String
    init(code: String) {
        self.code = code == "sync_store_generation_load_failed" ? code : "local_store_unavailable"
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "–"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "–"
        appVersion = "\(version) (\(build))"
    }
}

/// This branch intentionally has no ModelContext, Query, summary provider,
/// replacement preflight, or business lifecycle callback.
struct SafeOptionsView: View {
    let failure: SafeLocalCatalogFailure
    let opening: Bool
    init(failure: SafeLocalCatalogFailure, opening: Bool = false) { self.failure = failure; self.opening = opening }
    @EnvironmentObject private var auth: SupabaseAuthViewModel
    @AppStorage("appTheme") private var appTheme = "system"
    @AppStorage("appLanguage") private var appLanguage = "system"

    private var accountTitle: String {
        if auth.isRestoringSessionForPresentation { return L("sync.account.restoring") }
        if auth.isSessionTemporarilyUnavailableForPresentation { return L("sync.account.temporarilyUnavailable") }
        if auth.isSignedIn { return L("options.cloud.account.signedIn.title") }
        if auth.isTransitioning { return L("options.cloud.account.transitioning") }
        return L(auth.requiresSignInForPresentation ? "options.cloud.account.signedOut.title" : "options.cloud.account.unconfigured.title")
    }

    var body: some View {
        Form {
            Section {
                Label(L(opening ? "options.safe.opening" : "sync.local.unavailable.title"), systemImage: "externaldrive.badge.exclamationmark")
                Text(L(opening ? "sync.local.qualifying.detail" : "sync.local.unavailable.detail")).font(.footnote).foregroundStyle(.secondary)
                DisclosureGroup(L("common.details")) {
                    LabeledContent(L("options.safe.phase"), value: L("options.safe.opening"))
                    LabeledContent(L("options.safe.code"), value: opening ? "local_store_opening" : failure.code)
                    LabeledContent(L("options.safe.version"), value: failure.appVersion)
                }
                .accessibilityIdentifier("options.safe.diagnostics")
            } header: { SectionHeader(title: L("options.localDatabase.header"), systemImage: "externaldrive") }
            footer: { Text(L("options.safe.availableLater")) }

            Section {
                Text(accountTitle)
                if auth.isSignedIn {
                    if let email = auth.sessionInfo?.privacySafeDisplayEmail { Text(email).font(.footnote) }
                    Button(L("options.supabase.auth.signOut"), role: .destructive) { auth.signOut() }
                        .disabled(!auth.canSignOut)
                } else if auth.requiresSignInForPresentation {
                    Button(L("options.cloud.account.action.signIn")) { auth.signInWithGoogle() }
                        .disabled(!auth.canSignIn)
                    if auth.isWeChatEnabled {
                        Button(L("options.cloud.account.action.signInWeChat")) { auth.signInWithWeChat() }
                            .disabled(!auth.canSignInWithWeChat)
                    }
                } else if auth.isRestoringSessionForPresentation || auth.isSessionTemporarilyUnavailableForPresentation {
                    Text(L("sync.account.resumeAutomatically")).font(.footnote).foregroundStyle(.secondary)
                }
            } header: { SectionHeader(title: L("options.cloud.section.header"), systemImage: "icloud") }

            Section {
                ForEach(["system", "light", "dark"], id: \.self) { option in
                    OptionRow(title: L("options.theme.\(option == "system" ? "auto" : option).title"),
                        subtitle: L("options.theme.\(option == "system" ? "auto" : option).subtitle"),
                        isSelected: appTheme == option) { appTheme = option }
                }
            } header: { SectionHeader(title: L("options.theme.header"), systemImage: "paintbrush.fill") }

            Section {
                ForEach(["system", "zh", "it", "es", "en"], id: \.self) { option in
                    OptionRow(title: ["zh": "中文", "it": "Italiano", "es": "Español", "en": "English"][option]
                        ?? L("options.language.system.title"), subtitle: L("options.language.\(option).subtitle"),
                        isSelected: appLanguage == option) { appLanguage = option }
                }
            } header: { SectionHeader(title: L("options.language.header"), systemImage: "globe") }
        }
        .navigationTitle(L("options.title"))
        .accessibilityIdentifier("options.safe.root")
    }
}

// MARK: - Modelli per le opzioni

struct ThemeOption: Identifiable {
    let id: String          // "system" | "light" | "dark"
    let title: String
    let subtitle: String
}

struct LanguageOption: Identifiable {
    let id: String          // "system" | "zh" | "it" | "es" | "en"
    let title: String
    let subtitle: String
}

// MARK: - View principale

struct OptionsView: View {
    private let remoteCountFetcher: (any OptionsSyncRemoteCountFetching)?
    private let supabasePullPreviewService: SupabasePullPreviewService?
    private let syncEventOutboxDrainRecorder: (any SyncEventRecording)?
    private let deviceAuthorization: (any ShopDeviceAuthorizationChecking)?
    private let bindingStore: AccountBindingStore
    private let selectedShopStore: SelectedShopStore
    private let requestAutomaticCloudCheck: (() -> Void)?
    private let accountStoreReplacementRuntime: SyncOrchestrator?

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.modelContext) private var modelContext
    @Environment(\.localRootPresentationState) private var localPresentation
    @Environment(\.localModelGenerationIsCurrent) private var modelGenerationIsCurrent
    @Environment(\.foregroundCloudWorkflowActivityCenter) private var foregroundActivityCenter
    @EnvironmentObject private var supabaseAuthViewModel: SupabaseAuthViewModel
    @EnvironmentObject private var generationController: SyncStoreGenerationController
    @EnvironmentObject private var shopContextStore: ShopContextStore
    @EnvironmentObject private var productImageStore: ProductImageStore
    @AppStorage("appTheme") private var appTheme: String = "system"
    @AppStorage("appLanguage") private var appLanguage: String = "system"
    @StateObject private var localAuthorizationRevisionState = LocalAuthorizationRevisionState()
    @ObservedObject private var syncStateStore: SyncStateStore
    @StateObject private var syncSummaryProvider: OptionsSyncSummaryProvider
    @State private var isAccountDecisionDialogPresented = false
    @State private var accountReplacementError: String?
    @State private var accountReplacementTask: Task<Void, Never>?
    @State private var accountReplacementActivityToken = UUID()
    @State private var cloudCheckRequestTask: Task<Void, Never>?
    @State private var lastAutomaticCloudCheckRequestedAt: Date?

    @MainActor
    init(
        remoteCountFetcher: (any OptionsSyncRemoteCountFetching)? = nil,
        supabasePullPreviewService: SupabasePullPreviewService? = nil,
        syncStateStore: SyncStateStore,
        syncEventOutboxDrainRecorder: (any SyncEventRecording)? = nil,
        deviceAuthorization: (any ShopDeviceAuthorizationChecking)? = nil,
        bindingStore: AccountBindingStore = AccountBindingStore(),
        selectedShopStore: SelectedShopStore = SelectedShopStore(),
        requestAutomaticCloudCheck: (() -> Void)? = nil,
        accountStoreReplacementRuntime: SyncOrchestrator? = nil
    ) {
        self.remoteCountFetcher = remoteCountFetcher
        self.supabasePullPreviewService = supabasePullPreviewService
        _syncStateStore = ObservedObject(wrappedValue: syncStateStore)
        self.syncEventOutboxDrainRecorder = syncEventOutboxDrainRecorder
        self.deviceAuthorization = deviceAuthorization
        self.bindingStore = bindingStore
        self.selectedShopStore = selectedShopStore
        _syncSummaryProvider = StateObject(
            wrappedValue: OptionsSyncSummaryProvider(
                bindingStore: bindingStore,
                selectedShopStore: selectedShopStore
            )
        )
        self.requestAutomaticCloudCheck = requestAutomaticCloudCheck
        self.accountStoreReplacementRuntime = accountStoreReplacementRuntime
    }

    // Opzioni tema (equivalenti alle scelte Android)
    private var themeOptions: [ThemeOption] {
        [
            ThemeOption(
                id: "system",
                title: L("options.theme.auto.title"),
                subtitle: L("options.theme.auto.subtitle")
            ),
            ThemeOption(
                id: "light",
                title: L("options.theme.light.title"),
                subtitle: L("options.theme.light.subtitle")
            ),
            ThemeOption(
                id: "dark",
                title: L("options.theme.dark.title"),
                subtitle: L("options.theme.dark.subtitle")
            )
        ]
    }

    // Opzioni lingua (simili al menu della versione Android)
    private var languageOptions: [LanguageOption] {
        [
            LanguageOption(
                id: "system",
                title: L("options.language.system.title"),
                subtitle: L("options.language.system.subtitle")
            ),
            LanguageOption(
                id: "zh",
                title: "中文",
                subtitle: L("options.language.zh.subtitle")
            ),
            LanguageOption(
                id: "it",
                title: "Italiano",
                subtitle: L("options.language.it.subtitle")
            ),
            LanguageOption(
                id: "es",
                title: "Español",
                subtitle: L("options.language.es.subtitle")
            ),
            LanguageOption(
                id: "en",
                title: "English",
                subtitle: L("options.language.en.subtitle")
            )
        ]
    }

    var body: some View {
        return Form {
            Section {
                cloudAccountAndSyncPublicCard
            } header: {
                SectionHeader(title: L("options.cloud.section.header"), systemImage: "icloud")
            } footer: {
                Text(L("options.cloud.section.footer"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            // --- Sezione TEMA ---
            Section {
                ForEach(themeOptions) { option in
                    OptionRow(
                        title: option.title,
                        subtitle: option.subtitle,
                        isSelected: appTheme == option.id
                    ) {
                        appTheme = option.id
                    }
                }
            } header: {
                SectionHeader(title: L("options.theme.header"), systemImage: "paintbrush.fill")
            } footer: {
                Text(L("options.theme.footer"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            // --- Sezione LINGUA ---
            Section {
                ForEach(languageOptions) { option in
                    OptionRow(
                        title: option.title,
                        subtitle: option.subtitle,
                        isSelected: appLanguage == option.id
                    ) {
                        appLanguage = option.id
                    }
                }
            } header: {
                SectionHeader(title: L("options.language.header"), systemImage: "globe")
            } footer: {
                Text(L("options.language.footer"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            if canPresentBusinessSummary {
                Section {
                    localDatabaseStatusPublicCard
                        .accessibilityIdentifier("options.local-database-summary")
                } header: {
                    SectionHeader(title: L("options.localDatabase.header"), systemImage: "externaldrive")
                } footer: {
                    Text(L("options.localDatabase.footer"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle(L("options.title"))
        .background(LocalAuthorizationRevisionObservation(state: localAuthorizationRevisionState))
        .task {
            // Keep this scoped refresh off the synchronous appearance callback.
            guard !Task.isCancelled else { return }
            refreshOptionsSummaryProvider()
        }
        .onChange(of: ObjectIdentifier(modelContext.container)) { _, _ in
            refreshOptionsSummaryProvider()
        }
        .onDisappear {
            cloudCheckRequestTask?.cancel()
            cloudCheckRequestTask = nil
        }
        .onChange(of: summaryAuthSnapshot) { _, _ in
            refreshOptionsSummaryProvider()
        }
        .onChange(of: shopContextStore.context) { _, _ in
            refreshOptionsSummaryProvider()
        }
        .onChange(of: localAuthorizationRevisionState.revision) { _, _ in
            refreshOptionsSummaryProvider()
        }
        .onChange(of: presentedLocalDatabaseStatus) { _, _ in
            scheduleAutomaticCloudCheckIfNeeded()
        }
        .onChange(of: accountDecisionPresentationIdentity) { _, _ in
            // A new scope withdraws the old dialog. Recovery never opens one
            // automatically; its relevant explicit action remains in Options.
            isAccountDecisionDialogPresented = false
        }
        .onReceive(NotificationCenter.default.publisher(for: .historySessionsDidChange)) { _ in
            refreshOptionsSummaryProvider()
        }
        .onReceive(NotificationCenter.default.publisher(for: .localPendingChangesDidChange)) { _ in
            // Pending changes can notify synchronously inside the writer lease.
            Task { @MainActor in
                refreshOptionsSummaryProvider()
            }
        }
        .accountSyncDecisionDialog(
            isPresented: $isAccountDecisionDialogPresented,
            decision: accountSyncDecisionForPublicBanner,
            isCloudReplacementEnabled: isCloudReplacementEnabled,
            onChoose: handleAccountSyncChoice
        )
        .alert(
            L("options.accountDecision.error.title"),
            isPresented: Binding(
                get: { accountReplacementError != nil },
                set: { if !$0 { accountReplacementError = nil } }
            )
        ) {
            Button(L("common.ok"), role: .cancel) {}
        } message: {
            Text(accountReplacementError ?? "")
        }
    }

    private var cloudAccountAndSyncPublicCard: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let accountSyncDecision = accountSyncDecisionForPublicBanner {
                accountSyncDecisionBanner(accountSyncDecision)
                Divider()
            }

            if canPresentBusinessSummary {
                SupabaseAutomaticSyncStatusCard(
                    authViewModel: supabaseAuthViewModel,
                    syncState: syncStateStore.state,
                    hasLiveInvocation: accountStoreReplacementRuntime?.hasCurrentPresentationInvocation == true,
                    pendingCount: syncSummaryProvider.localPendingAttentionCount,
                    baselineSummary: syncSummaryProvider.supabaseBaselineSummary,
                    accountSyncDecision: accountSyncDecisionForPublicBanner,
                    reviewAccountDecision: {
                        presentAccountDecisionManually()
                    },
                    requestAutomaticCloudCheck: requestAutomaticCloudCheckNow,
                    requestExplicitRecovery: requestExplicitRecoveryNow
                )
                .accessibilityIdentifier("options.sync-business-summary")
                if !syncSummaryProvider.catalogConflictAttention.isEmpty {
                    DisclosureGroup {
                        ForEach(syncSummaryProvider.catalogConflictAttention) { item in
                            Button(item.title) {
                                guard canPresentBusinessSummary else { return }
                                _ = localPresentation?.requestCatalogConflictReview(remoteID: item.remoteID,
                                    changeID: item.changeID, presentationID: localPresentation?.currentPresentationID)
                            }
                            .accessibilityIdentifier("task145.catalog.attention.\(item.remoteID.uuidString.lowercased())")
                        }
                    } label: {
                        Text(L("product.resolution.action"))
                            .accessibilityIdentifier("task145.catalog.attention")
                    }
                }
            } else {
                Text(L(localSummaryUnavailableDetailKey))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("options.business-summary-unavailable")
            }

            Divider()
            cloudAccountPublicHeader
        }
        .frame(maxWidth: dynamicTypeSize.isAccessibilitySize ? .infinity : nil, alignment: .leading)
        .padding(.vertical, 4)
    }

    private func accountSyncDecisionBanner(_ decision: AccountSyncDecision) -> some View {
        let usesAccessibilityStack = dynamicTypeSize.isAccessibilitySize
        let layout = usesAccessibilityStack
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 12))
        return layout {
            Image(systemName: "person.crop.circle.badge.exclamationmark")
                .foregroundStyle(.orange)
                .frame(width: usesAccessibilityStack ? nil : 28)

            VStack(alignment: .leading, spacing: 3) {
                Text(accountDecisionTitle(decision))
                    .font(.subheadline.weight(.semibold))
                Text(L("options.accountDecision.banner.detail"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            if !usesAccessibilityStack { Spacer(minLength: 8) }

            Button {
                presentAccountDecisionManually()
            } label: {
                Label(L("options.accountDecision.review"), systemImage: "checkmark.shield")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var cloudAccountPublicHeader: some View {
        if dynamicTypeSize.isAccessibilitySize {
            // Give the complete account text the form row's available width.
            // The action remains separate when accessibility fonts are large.
            VStack(alignment: .leading, spacing: 12) {
                // A Form aligns native Label titles by outdenting their icon.
                // Use the row's explicit width for both at accessibility sizes.
                HStack(alignment: .top, spacing: 12) {
                    cloudAccountStatusIcon.accessibilityHidden(true)
                    cloudAccountStatusText
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
                cloudAccountActionButton
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            #if DEBUG
            .onAppear {
                Task144LocalAvailabilityRootFixture.current?.noteOptionsAccountLayout(
                    dynamicTypeSize: dynamicTypeSize, usesAccessibilityStack: true)
            }
            #endif
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 12) {
                    cloudAccountStatusLabel
                    Spacer(minLength: 12)
                    cloudAccountActionButton
                }

                VStack(alignment: .leading, spacing: 12) {
                    cloudAccountStatusLabel
                    cloudAccountActionButton
                }
            }
            #if DEBUG
            .onAppear {
                Task144LocalAvailabilityRootFixture.current?.noteOptionsAccountLayout(
                    dynamicTypeSize: dynamicTypeSize, usesAccessibilityStack: false)
            }
            #endif
        }
    }

    private var cloudAccountStatusLabel: some View {
        Label {
            cloudAccountStatusText
        } icon: {
            cloudAccountStatusIcon
        }
        .accessibilityElement(children: .combine)
    }

    private var cloudAccountStatusText: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(cloudAccountTitle)
                .font(.subheadline)
                .fontWeight(.semibold)
                .fixedSize(horizontal: false, vertical: true)
            Text(cloudAccountDetail)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var cloudAccountStatusIcon: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(cloudAccountColor.opacity(0.14))
            if dynamicTypeSize.isAccessibilitySize {
                Image(systemName: cloudAccountSystemImage)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 20, height: 20)
                    .foregroundStyle(cloudAccountColor)
            } else {
                Image(systemName: cloudAccountSystemImage)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(cloudAccountColor)
            }
        }
        .frame(width: 36, height: 36)
    }

    @ViewBuilder
    private var cloudAccountActionButton: some View {
        if supabaseAuthViewModel.isSignedIn {
            Button(role: .destructive) {
                supabaseAuthViewModel.signOut()
            } label: {
                if dynamicTypeSize.isAccessibilitySize {
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: "rectangle.portrait.and.arrow.right")
                            .accessibilityHidden(true)
                        Text(L("options.supabase.auth.signOut"))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Label(L("options.supabase.auth.signOut"), systemImage: "rectangle.portrait.and.arrow.right")
                }
            }
            .buttonStyle(.borderless)
            .font(.subheadline.weight(.semibold))
            .disabled(!supabaseAuthViewModel.canSignOut)
        } else if supabaseAuthViewModel.isTransitioning {
            HStack(spacing: 10) {
                ProgressView()
                Text(L("options.cloud.account.transitioning"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        } else if supabaseAuthViewModel.requiresSignInForPresentation {
            VStack(alignment: .leading, spacing: 10) {
                Button {
                    supabaseAuthViewModel.signInWithGoogle()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "person.crop.circle.badge.plus")
                        Text(L("options.cloud.account.action.signIn"))
                    }
                    .frame(minWidth: 112, alignment: .center)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .tint(.blue)
                .disabled(!supabaseAuthViewModel.canSignIn)

                if supabaseAuthViewModel.isWeChatEnabled {
                    Button {
                        supabaseAuthViewModel.signInWithWeChat()
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "message.fill")
                            Text(L("options.cloud.account.action.signInWeChat"))
                        }
                        .frame(minWidth: 112, alignment: .center)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .tint(.green)
                    .disabled(!supabaseAuthViewModel.canSignInWithWeChat)
                    .accessibilityLabel(L("options.cloud.account.action.signInWeChat.accessibility"))
                }
            }
        }
    }

    private var localDatabaseStatusPublicCard: some View {
        let status = localDatabaseStatus
        return VStack(alignment: .leading, spacing: 12) {
            Label {
                VStack(alignment: .leading, spacing: 3) {
                    Text(L(status.titleKey))
                        .font(.subheadline)
                        .fontWeight(.semibold)
                    Text(L(status.detailKey))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } icon: {
                Image(systemName: localDatabaseSystemImage(for: status))
                    .foregroundStyle(localDatabaseColor(for: status))
            }
            .accessibilityElement(children: .combine)

            VStack(alignment: .leading, spacing: 8) {
                LabeledContent(L("options.localDatabase.products"), value: "\(syncSummaryProvider.localDatabaseSummary.products)")
                LabeledContent(L("options.localDatabase.suppliers"), value: "\(syncSummaryProvider.localDatabaseSummary.suppliers)")
                LabeledContent(L("options.localDatabase.categories"), value: "\(syncSummaryProvider.localDatabaseSummary.categories)")
                LabeledContent(L("options.localDatabase.prices"), value: "\(syncSummaryProvider.localDatabaseSummary.productPrices)")
                LabeledContent(L("options.localDatabase.historySessions"), value: "\(syncSummaryProvider.localDatabaseSummary.historySessions)")

                if let appliedAt = syncSummaryProvider.supabaseBaselineSummary.appliedAt {
                    LabeledContent(
                        L("options.supabase.baseline.lastPull"),
                        value: appliedAt.formatted(date: .abbreviated, time: .shortened)
                    )
                }
            }
            .font(.footnote)
        }
        .padding(.vertical, 4)
    }

    private var cloudAccountTitle: String {
        if supabaseAuthViewModel.isRestoringSessionForPresentation { return L("sync.account.restoring") }
        if supabaseAuthViewModel.isSessionTemporarilyUnavailableForPresentation { return L("sync.account.temporarilyUnavailable") }
        switch supabaseAuthViewModel.state {
        case .unconfigured:
            return L("options.cloud.account.unconfigured.title")
        case .signedOut:
            return L("options.cloud.account.signedOut.title")
        case .signingIn:
            return L("options.cloud.account.signingIn.title")
        case .signedIn:
            return L("options.cloud.account.signedIn.title")
        case .signingOut:
            return L("options.cloud.account.signingOut.title")
        case .failed:
            return L("options.cloud.account.failed.title")
        }
    }

    private var cloudAccountDetail: String {
        if supabaseAuthViewModel.isRestoringSessionForPresentation
            || supabaseAuthViewModel.isSessionTemporarilyUnavailableForPresentation { return L("sync.account.resumeAutomatically") }
        switch supabaseAuthViewModel.state {
        case .unconfigured:
            return L("options.cloud.account.unconfigured.detail")
        case .signedOut:
            return L("options.cloud.account.signedOut.detail")
        case .signingIn:
            return L("options.cloud.account.signingIn.detail")
        case .signedIn:
            if let email = supabaseAuthViewModel.sessionInfo?.privacySafeDisplayEmail {
                return L("options.cloud.account.signedIn.email", email)
            }
            return L("options.cloud.account.signedIn.detail")
        case .signingOut:
            return L("options.cloud.account.signingOut.detail")
        case .failed(let error):
            if case .wechat(let weChatError) = error {
                return localizedWeChatError(weChatError)
            }
            return L("options.cloud.account.failed.detail")
        }
    }

    private func localizedWeChatError(_ error: WeChatAuthError) -> String {
        switch error {
        case .providerNotConfigured:
            return L("options.cloud.account.wechat.error.notConfigured")
        case .appNotInstalled:
            return L("options.cloud.account.wechat.error.notInstalled")
        case .userCancelled:
            return L("options.cloud.account.wechat.error.cancelled")
        case .userDenied:
            return L("options.cloud.account.wechat.error.denied")
        case .stateMismatch, .stateExpired, .callbackDuplicate:
            return L("options.cloud.account.wechat.error.invalidCallback")
        case .codeMissing, .backendTemporary:
            return L("options.cloud.account.wechat.error.temporary")
        case .identityConflict:
            return L("options.cloud.account.wechat.error.conflict")
        case .accountSuspended:
            return L("options.cloud.account.wechat.error.suspended")
        case .sessionExpired:
            return L("options.cloud.account.wechat.error.sessionExpired")
        }
    }

    private var cloudAccountSystemImage: String {
        switch supabaseAuthViewModel.state {
        case .unconfigured, .failed:
            return "exclamationmark.triangle.fill"
        case .signedOut:
            return "person.crop.circle.badge.plus"
        case .signingIn, .signingOut:
            return "hourglass"
        case .signedIn:
            return "person.crop.circle.badge.checkmark"
        }
    }

    private var cloudAccountColor: Color {
        switch supabaseAuthViewModel.state {
        case .signedIn:
            return .green
        case .failed, .unconfigured:
            return .orange
        case .signedOut:
            return .blue
        case .signingIn, .signingOut:
            return .secondary
        }
    }

    private var canPresentBusinessSummary: Bool {
        _ = localAuthorizationRevisionState.revision
        return modelGenerationIsCurrent()
            && syncSummaryProvider.isBusinessSummaryCurrent(
                context: modelContext,
                localOwnerUserID: supabaseAuthViewModel.localMutationOwnerUserID
            )
    }

    private var localSummaryUnavailableDetailKey: String {
        if syncSummaryProvider.hasLocalStateReadFailure { return "sync.local.unavailable.detail" }
        if case .blocked(.localStateUnavailable) = syncStateStore.state.phase { return "sync.local.unavailable.detail" }
        if case .blocked(.deviceNotActive) = syncStateStore.state.phase { return "sync.local.restricted.detail" }
        return generationController.activeManifest == nil
            ? "sync.local.firstDownload.waiting" : "sync.local.qualifying.detail"
    }

    private var presentedLocalDatabaseStatus: LocalDatabaseCloudStatus? {
        canPresentBusinessSummary ? localDatabaseStatus : nil
    }

    private var hasSyncCountDrift: Bool {
        syncSummaryProvider.hasSyncCountDrift
    }

    private var localDatabaseStatus: LocalDatabaseCloudStatus {
        LocalDatabaseCloudStatusResolver.resolve(localDatabaseStatusInput)
    }

    private var localDatabaseStatusInput: LocalDatabaseCloudStatusInput {
        LocalDatabaseCloudStatusInput(
            isSignedIn: supabaseAuthViewModel.isSignedIn,
            isAuthFailed: cloudAuthHasFailed,
            isLoading: syncSummaryProvider.isLoading,
            localSummary: syncSummaryProvider.localDatabaseSummary,
            pendingCount: syncSummaryProvider.localPendingAttentionCount,
            baselineStatus: syncSummaryProvider.supabaseBaselineSummary.status,
            hasAccountDecision: syncSummaryProvider.accountSyncDecision != nil,
            hasAlignedCounts: syncSummaryProvider.syncCountDriftReport?.isAligned == true,
            hasCountDrift: hasSyncCountDrift,
            syncCountDriftCheckFailed: syncSummaryProvider.syncCountDriftCheckFailed,
            needsRemoteCountVerification: syncSummaryProvider.needsRemoteCountVerification,
            isCheckingRemoteCounts: syncSummaryProvider.isCheckingRemoteCounts,
            syncPhase: syncStateStore.state.phase,
            lastOutcome: syncStateStore.state.lastOutcome,
            isAuthRestoring: supabaseAuthViewModel.isRestoringSessionForPresentation,
            isAuthTemporarilyUnavailable: supabaseAuthViewModel.isSessionTemporarilyUnavailableForPresentation,
            hasLocalStateReadFailure: syncSummaryProvider.hasLocalStateReadFailure,
            isLocalSummaryQualified: canPresentBusinessSummary,
            hasLiveInvocation: accountStoreReplacementRuntime?.hasCurrentPresentationInvocation == true,
            hasCatalogConflictAttention: !syncSummaryProvider.catalogConflictAttention.isEmpty
        )
    }

    private var accountSyncDecisionForPublicBanner: AccountSyncDecision? {
        guard modelGenerationIsCurrent(), syncSummaryProvider.isAccountDecisionCurrent(
            context: modelContext,
            localOwnerUserID: supabaseAuthViewModel.localMutationOwnerUserID,
            authSnapshot: summaryAuthSnapshot
        ) else { return nil }
        return syncSummaryProvider.accountSyncDecision
    }

    private var accountDecisionPresentationIdentity: String? {
        guard let decision = accountSyncDecisionForPublicBanner,
              let userID = authenticatedUserID else { return nil }
        let accountHash = AccountBindingStore.accountHash(for: userID)
        let activeStoreIdentity = selectedShopStore
            .selectedShop(accountHash: accountHash)?.localStoreIdentity ?? .anonymous
        return AccountSyncDecisionDialogPolicy.presentationIdentity(
            decision: decision,
            currentAccountHash: accountHash,
            activeStoreIdentity: activeStoreIdentity,
            currentBinding: bindingStore.currentBinding,
            pendingReplacement: bindingStore.pendingReplacement
        )
    }

    private var authenticatedUserID: UUID? {
        AccountSyncDecisionDialogPolicy.authenticatedUserID(
            isSignedIn: supabaseAuthViewModel.isSignedIn,
            isTransitioning: supabaseAuthViewModel.isTransitioning,
            sessionInfo: supabaseAuthViewModel.sessionInfo
        )
    }

    private var accountStoreReplacementPreflight: AccountStoreReplacementPreflight? {
        guard !syncSummaryProvider.isLoading,
              !syncSummaryProvider.isStale,
              let decision = accountSyncDecisionForPublicBanner,
              let userID = authenticatedUserID else {
            return nil
        }
        let accountHash = AccountBindingStore.accountHash(for: userID)
        guard shopContextStore.context.accountHash == accountHash,
              shopContextStore.context.syncAllowed,
              let resolvedShop = shopContextStore.context.selectedShop,
              let persistedShop = selectedShopStore.selectedShop(accountHash: accountHash),
              resolvedShop.shopID == persistedShop.shopID,
              resolvedShop.localStoreIdentity == persistedShop.localStoreIdentity else {
            return nil
        }
        guard AccountSyncDecisionDialogPolicy.isCloudReplacementEnabled(
            for: decision,
            hasAuthenticatedAccount: true,
            isShopResolutionReady: selectedShopStore.isResolutionReady(accountHash: accountHash),
            selectedStoreIdentity: persistedShop.localStoreIdentity
        ) else {
            return nil
        }
        let storeIdentity = persistedShop.localStoreIdentity
        return AccountStoreReplacementPreflight(
            userID: userID,
            storeIdentity: storeIdentity
        )
    }

    private var isCloudReplacementEnabled: Bool {
        accountStoreReplacementPreflight != nil
            && accountStoreReplacementRuntime != nil
            && accountReplacementTask == nil
            && !foregroundActivityCenter.isBusy
            && productImageStore.canBeginAccountStoreReplacement
    }

    private func localDatabaseSystemImage(for status: LocalDatabaseCloudStatus) -> String {
        switch status {
        case .empty:
            return "tray"
        case .loading, .firstDownloadWaiting, .checkingCloud:
            return "arrow.triangle.2.circlepath.icloud"
        case .reconciling:
            return "arrow.triangle.2.circlepath"
        case .upToDate:
            return "checkmark.seal.fill"
        case .needsDownload:
            return "arrow.down.circle.fill"
        case .offlineCloudCheckPending:
            return "wifi.slash"
        case .requiresUserAction:
            return "exclamationmark.triangle.fill"
        case .pendingLocalChanges:
            return "paperplane.circle.fill"
        }
    }

    private func localDatabaseColor(for status: LocalDatabaseCloudStatus) -> Color {
        switch status {
        case .empty, .needsDownload:
            return .secondary
        case .loading, .firstDownloadWaiting:
            return .secondary
        case .checkingCloud, .reconciling:
            return .accentColor
        case .upToDate:
            return .green
        case .pendingLocalChanges, .offlineCloudCheckPending:
            return .orange
        case .requiresUserAction:
            return .red
        }
    }

    private var shouldRequestAutomaticCloudCheck: Bool {
        LocalDatabaseCloudStatusResolver.shouldRequestAutomaticCloudCheck(localDatabaseStatusInput)
    }

    private var cloudAuthHasFailed: Bool {
        if case .failed = supabaseAuthViewModel.state {
            return true
        }
        return false
    }

    private func handleAccountSyncChoice(_ choice: AccountSyncUserChoice) {
        switch choice {
        case .cancel, .exportAndCancel, .keepLocalData:
            isAccountDecisionDialogPresented = false
        case .discardLocalAndBind:
            #if DEBUG
            Task144RootObservation.recordScopeReplacementPhase("options.discard-choice.enter")
            #endif
            beginAccountStoreReplacement()
        case .merge,
             .replaceLocalWithCloud,
             .uploadLocalToCloud,
             .switchStore,
             .createStoreAndPull:
            // Legacy choices intentionally fail closed: they used to rewrite the
            // binding without proving that the local transaction had completed.
            isAccountDecisionDialogPresented = false
            accountReplacementError = L("options.accountDecision.error.unsupported")
        }
    }

    private func beginAccountStoreReplacement() {
        #if DEBUG
        Task144RootObservation.recordScopeReplacementPhase("options.begin.enter")
        #endif
        isAccountDecisionDialogPresented = false
        guard accountReplacementTask == nil else {
            #if DEBUG
            Task144RootObservation.recordScopeReplacementPhase("options.reject.task-busy")
            #endif
            accountReplacementError = L("options.accountDecision.error.busy")
            return
        }
        guard authenticatedUserID != nil else {
            #if DEBUG
            Task144RootObservation.recordScopeReplacementPhase("options.reject.auth")
            #endif
            accountReplacementError = L("options.accountDecision.error.auth")
            return
        }
        guard let initialPreflight = accountStoreReplacementPreflight else {
            #if DEBUG
            Task144RootObservation.recordScopeReplacementPhase("options.reject.preflight")
            #endif
            accountReplacementError = L("options.accountDecision.error.shop")
            return
        }
        guard let accountStoreReplacementRuntime,
              !foregroundActivityCenter.isBusy,
              productImageStore.beginAccountStoreReplacementLease() else {
            #if DEBUG
            Task144RootObservation.recordScopeReplacementPhase("options.reject.runtime-or-activity-or-image-lease")
            #endif
            accountReplacementError = L("options.accountDecision.error.busy")
            return
        }

        #if DEBUG
        Task144RootObservation.recordScopeReplacementPhase("options.admission.passed")
        #endif
        let replacementCoordinator = AccountStoreReplacementCoordinator(
            context: modelContext,
            bindingStore: bindingStore
        )
        if let journalPresentationIdentity = accountDecisionPresentationIdentity {
            _ = bindingStore.markDecisionIdentityAutomaticallyPresented(
                journalPresentationIdentity
            )
        }

        foregroundActivityCenter.setActive(
            .cloudReview,
            true,
            token: accountReplacementActivityToken
        )
        accountReplacementTask = Task { @MainActor in
            #if DEBUG
            Task144RootObservation.recordScopeReplacementPhase("options.task.enter")
            #endif
            defer {
                productImageStore.endAccountStoreReplacementLease()
                foregroundActivityCenter.setActive(
                    .cloudReview,
                    false,
                    token: accountReplacementActivityToken
                )
                accountReplacementTask = nil
                refreshOptionsSummaryProvider()
                #if DEBUG
                Task144RootObservation.recordScopeReplacementPhase("options.task.exit")
                #endif
            }
            do {
                #if DEBUG
                Task144RootObservation.recordScopeReplacementPhase("options.runtime-call.enter")
                #endif
                _ = try await accountStoreReplacementRuntime.performAccountStoreReplacement {
                    #if DEBUG
                    Task144RootObservation.recordScopeReplacementPhase("options.real-operation.enter")
                    #endif
                    #if DEBUG
                    defer { Task144RootObservation.recordScopeReplacementPhase("options.real-operation.exit") }
                    #endif
                    guard authenticatedUserID != nil else {
                        #if DEBUG
                        Task144RootObservation.recordScopeReplacementPhase("options.operation.reject.auth")
                        #endif
                        throw AccountStoreReplacementPreflightError.authenticationUnavailable
                    }
                    guard let currentPreflight = accountStoreReplacementPreflight else {
                        #if DEBUG
                        Task144RootObservation.recordScopeReplacementPhase("options.operation.reject.preflight")
                        #endif
                        throw AccountStoreReplacementPreflightError.shopUnavailable
                    }
                    guard currentPreflight == initialPreflight else {
                        #if DEBUG
                        Task144RootObservation.recordScopeReplacementPhase("options.operation.reject.context")
                        #endif
                        throw AccountStoreReplacementPreflightError.contextChanged
                    }
                    guard foregroundActivityCenter.isExclusivelyActive(
                        .cloudReview,
                        token: accountReplacementActivityToken
                    ) else {
                        #if DEBUG
                        Task144RootObservation.recordScopeReplacementPhase("options.operation.reject.activity")
                        #endif
                        throw AccountStoreReplacementPreflightError.contextChanged
                    }
                    #if DEBUG
                    Task144RootObservation.recordScopeReplacementPhase("options.real-operation.invoke-journal")
                    #endif
                    return try replacementCoordinator
                        .discardLocalDataAndBind(
                            userID: initialPreflight.userID,
                            storeIdentity: initialPreflight.storeIdentity
                        )
                }
                #if DEBUG
                Task144RootObservation.recordScopeReplacementPhase("options.runtime-call.return")
                #endif
            } catch AccountStoreReplacementPreflightError.authenticationUnavailable {
                #if DEBUG
                Task144RootObservation.recordScopeReplacementPhase("options.catch.auth")
                #endif
                accountReplacementError = L("options.accountDecision.error.auth")
            } catch AccountStoreReplacementPreflightError.shopUnavailable {
                #if DEBUG
                Task144RootObservation.recordScopeReplacementPhase("options.catch.preflight")
                #endif
                accountReplacementError = L("options.accountDecision.error.shop")
            } catch AccountStoreReplacementPreflightError.contextChanged {
                #if DEBUG
                Task144RootObservation.recordScopeReplacementPhase("options.catch.context")
                #endif
                accountReplacementError = L("options.accountDecision.error.busy")
            } catch AccountStoreReplacementRuntimeError.alreadyInProgress {
                #if DEBUG
                Task144RootObservation.recordScopeReplacementPhase("options.catch.already-in-progress")
                #endif
                accountReplacementError = L("options.accountDecision.error.busy")
            } catch {
                #if DEBUG
                Task144RootObservation.recordScopeReplacementPhase("options.catch.other")
                #endif
                accountReplacementError = error.localizedDescription
            }
        }
    }

    private var summaryAuthSnapshot: OptionsSyncAuthSnapshot {
        OptionsSyncAuthSnapshot(isSignedIn: supabaseAuthViewModel.isSignedIn,
                                userID: supabaseAuthViewModel.sessionInfo?.userID)
    }

    private func refreshOptionsSummaryProvider() {
        syncSummaryProvider.refreshAll(
            context: modelContext,
            authViewModel: supabaseAuthViewModel,
            remoteCountFetcher: remoteCountFetcher,
            refreshReason: "options-view"
        )
        if accountSyncDecisionForPublicBanner == nil {
            isAccountDecisionDialogPresented = false
        }
        scheduleAutomaticCloudCheckIfNeeded()
    }

    private func presentAccountDecisionAutomaticallyIfNeeded() {
        guard accountReplacementTask == nil,
              let decision = accountSyncDecisionForPublicBanner,
              AccountSyncDecisionDialogPolicy.allowsCloudReplacement(for: decision),
              let identity = accountDecisionPresentationIdentity,
              !bindingStore.isAutomaticDecisionPresentationDisabled,
              AccountSyncDecisionDialogPolicy.shouldPresentAutomatically(
                identity: identity,
                alreadyPresented: bindingStore.automaticallyPresentedDecisionIdentities
              ),
              bindingStore.markDecisionIdentityAutomaticallyPresented(identity) else {
            return
        }
        isAccountDecisionDialogPresented = true
    }

    private func presentAccountDecisionManually() {
        guard accountReplacementTask == nil,
              AccountSyncDecisionDialogPolicy.canPresentManually(
            identity: accountDecisionPresentationIdentity
        ) else {
            return
        }
        isAccountDecisionDialogPresented = true
    }

    private func scheduleAutomaticCloudCheckIfNeeded() {
        cloudCheckRequestTask?.cancel()
        cloudCheckRequestTask = nil
        guard canPresentBusinessSummary else { return }
        cloudCheckRequestTask = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: 300_000_000) } catch { return }
            guard !Task.isCancelled, canPresentBusinessSummary else { return }
            requestAutomaticCloudCheckIfNeeded()
        }
    }

    private func requestAutomaticCloudCheckIfNeeded(now: Date = Date()) {
        guard canPresentBusinessSummary, shouldRequestAutomaticCloudCheck else {
            return
        }
        if let lastAutomaticCloudCheckRequestedAt,
           now.timeIntervalSince(lastAutomaticCloudCheckRequestedAt) < 2 {
            return
        }
        lastAutomaticCloudCheckRequestedAt = now
        requestAutomaticCloudCheckNow()
    }

    private func requestAutomaticCloudCheckNow() {
        guard canPresentBusinessSummary else { return }
        if let requestAutomaticCloudCheck {
            requestAutomaticCloudCheck()
        } else {
            NotificationCenter.default.post(name: .automaticCloudCheckRequested, object: nil)
        }
    }

    private func requestExplicitRecoveryNow() {
        accountStoreReplacementRuntime?.retryRootActionIfPossible()
    }

    private func accountDecisionTitle(_ decision: AccountSyncDecision) -> String {
        switch decision.action {
        case .promptBootstrapUpload:
            return L("options.accountDecision.bootstrap.title")
        case .promptMergeReplaceUploadExportCancel:
            return L("options.accountDecision.merge.title")
        case .promptRemoteVerification:
            return L("options.accountDecision.verify.title")
        case .promptSwitchStoreOrCreateStore:
            return L("options.accountDecision.switch.title")
        case .promptOwnerStoreReview(let reason):
            return L(accountDecisionTitleKey(for: reason))
        case .noOp,
             .pushPendingDrainEventsLightReconcile,
             .markConflictStale,
             .applyRemoteTombstone,
             .dedupeHistoryFingerprint,
             .useRemoteOrdering,
             .drainEventsLightReconcile,
             .keepAnonymousOrPreviousOwnerBound:
            return L("options.accountDecision.title")
        }
    }

    private func accountDecisionTitleKey(for reason: OwnerStoreBindingReviewReason) -> String {
        switch reason {
        case .unboundDirty:
            return "options.accountDecision.unboundDirty.title"
        case .accountMismatch:
            return "options.accountDecision.accountMismatch.title"
        case .shopMismatch:
            return "options.accountDecision.shopMismatch.title"
        case .bindingMetadataMismatch, .replacementInterrupted:
            return "options.accountDecision.bindingRepair.title"
        case .localStateUnavailable:
            return "options.accountDecision.localStateUnavailable.title"
        case .shopContextUnavailable:
            return "options.accountDecision.shopContextUnavailable.title"
        }
    }

}

nonisolated struct LocalDatabasePublicSummary: Equatable {
    var products: Int
    var suppliers: Int
    var categories: Int
    var productPrices: Int
    var historySessions: Int
    var pendingOutbox: Int
    var lastSuccessfulSync: Date?

    init(
        products: Int,
        suppliers: Int,
        categories: Int,
        productPrices: Int,
        historySessions: Int,
        pendingOutbox: Int = 0,
        lastSuccessfulSync: Date? = nil
    ) {
        self.products = products
        self.suppliers = suppliers
        self.categories = categories
        self.productPrices = productPrices
        self.historySessions = historySessions
        self.pendingOutbox = pendingOutbox
        self.lastSuccessfulSync = lastSuccessfulSync
    }

    static let empty = LocalDatabasePublicSummary(
        products: 0,
        suppliers: 0,
        categories: 0,
        productPrices: 0,
        historySessions: 0,
        pendingOutbox: 0,
        lastSuccessfulSync: nil
    )

    var isCatalogEmpty: Bool {
        products == 0 && suppliers == 0 && categories == 0
    }

    static func make(context: ModelContext) throws -> LocalDatabasePublicSummary {
        let snapshot = try makeReconciliationAware(context: context)
        return LocalDatabasePublicSummary(
            products: snapshot.products,
            suppliers: snapshot.suppliers,
            categories: snapshot.categories,
            productPrices: snapshot.productPrices,
            historySessions: snapshot.historySessions
        )
    }
}

enum LocalDatabaseCloudStatus: Equatable {
    case loading
    case firstDownloadWaiting
    case empty
    case pendingLocalChanges
    case checkingCloud
    case reconciling
    case upToDate
    case needsDownload
    case offlineCloudCheckPending
    case requiresUserAction(LocalDatabaseUserActionReason)

    var titleKey: String {
        switch self {
        case .loading:
            return "options.localDatabase.loading.title"
        case .firstDownloadWaiting:
            return "sync.local.firstDownload.title"
        case .empty:
            return "options.localDatabase.empty.title"
        case .pendingLocalChanges:
            return "options.localDatabase.pending.title"
        case .checkingCloud:
            return "options.localDatabase.checking.title"
        case .reconciling:
            return "options.localDatabase.reconciling.title"
        case .upToDate:
            return "options.localDatabase.ready.title"
        case .needsDownload:
            return "options.localDatabase.needsDownload.title"
        case .offlineCloudCheckPending:
            return "options.localDatabase.offline.title"
        case .requiresUserAction(let reason):
            return reason.titleKey
        }
    }

    var detailKey: String {
        switch self {
        case .loading:
            return "options.localDatabase.loading.detail"
        case .firstDownloadWaiting:
            return "sync.local.firstDownload.waiting"
        case .empty:
            return "options.localDatabase.empty.detail"
        case .pendingLocalChanges:
            return "options.localDatabase.pending.detail"
        case .checkingCloud:
            return "options.localDatabase.checking.detail"
        case .reconciling:
            return "options.localDatabase.reconciling.detail"
        case .upToDate:
            return "options.localDatabase.ready.detail"
        case .needsDownload:
            return "options.localDatabase.needsDownload.detail"
        case .offlineCloudCheckPending:
            return "options.localDatabase.offline.detail"
        case .requiresUserAction(let reason):
            return reason.detailKey
        }
    }
}

enum LocalDatabaseUserActionReason: Equatable {
    case signInRequired
    case cloudPermissionProblem
    case cloudCheckFailed
    case accountMismatch
    case localStateUnavailable
    case requiresChoice

    var titleKey: String {
        switch self {
        case .signInRequired:
            return "options.localDatabase.signInRequired.title"
        case .cloudPermissionProblem:
            return "options.localDatabase.permissionProblem.title"
        case .cloudCheckFailed:
            return "options.supabase.automaticSync.root.error.title"
        case .accountMismatch:
            return "options.localDatabase.accountMismatch.title"
        case .localStateUnavailable:
            return "options.localDatabase.localStateProblem.title"
        case .requiresChoice:
            return "options.localDatabase.conflictReview.title"
        }
    }

    var detailKey: String {
        switch self {
        case .signInRequired:
            return "options.localDatabase.signInRequired.detail"
        case .cloudPermissionProblem:
            return "options.localDatabase.permissionProblem.detail"
        case .cloudCheckFailed:
            return "options.supabase.automaticSync.root.error.detail"
        case .accountMismatch:
            return "options.localDatabase.accountMismatch.detail"
        case .localStateUnavailable:
            return "options.localDatabase.localStateProblem.detail"
        case .requiresChoice:
            return "options.localDatabase.conflictReview.detail"
        }
    }
}

struct LocalDatabaseCloudStatusInput: Equatable {
    var isSignedIn: Bool
    var isAuthFailed: Bool
    var isLoading: Bool
    var localSummary: LocalDatabasePublicSummary
    var pendingCount: Int
    var baselineStatus: SupabaseCatalogBaselineDebugStatus
    var hasAccountDecision: Bool
    var hasAlignedCounts: Bool
    var hasCountDrift: Bool
    var syncCountDriftCheckFailed: Bool
    var needsRemoteCountVerification: Bool
    var isCheckingRemoteCounts: Bool
    var syncPhase: SyncPhase
    var lastOutcome: SyncOutcome?
    var isAuthRestoring = false
    var isAuthTemporarilyUnavailable = false
    var hasLocalStateReadFailure = false
    var isLocalSummaryQualified = true
    var hasLiveInvocation = true
    var hasCatalogConflictAttention = false
}

enum LocalDatabaseCloudStatusResolver {
    static func resolve(_ input: LocalDatabaseCloudStatusInput) -> LocalDatabaseCloudStatus {
        if input.hasLocalStateReadFailure || input.blockingReason == .localStateUnavailable {
            return .requiresUserAction(.localStateUnavailable)
        }
        if input.baselineStatus == .accountMismatch { return .requiresUserAction(.accountMismatch) }
        if input.blockingReason == .deviceNotActive { return .requiresUserAction(.cloudPermissionProblem) }
        if input.hasAccountDecision || input.hasCatalogConflictAttention { return .requiresUserAction(.requiresChoice) }
        if !input.isSignedIn && !input.isAuthRestoring && !input.isAuthTemporarilyUnavailable {
            return .requiresUserAction(.signInRequired)
        }
        if input.isAuthFailed && !input.isAuthRestoring && !input.isAuthTemporarilyUnavailable {
            return .requiresUserAction(.cloudPermissionProblem)
        }
        if input.isLoading { return .loading }
        if !input.isLocalSummaryQualified || (input.localSummary.isCatalogEmpty && input.baselineStatus != .valid) {
            return .firstDownloadWaiting
        }
        if input.localSummary.isCatalogEmpty { return .empty }
        if input.isAuthRestoring || input.isAuthTemporarilyUnavailable { return .offlineCloudCheckPending }
        if input.isNetworkBlocked {
            return .offlineCloudCheckPending
        }
        if isAlignedWithNonBlockingCloudEvent(input) {
            return .upToDate
        }
        if let blockingReason = input.blockingReason {
            return .requiresUserAction(userActionReason(for: blockingReason))
        }
        if input.isAutomaticWorkActive {
            return input.syncPhase == .checking ? .checkingCloud : .reconciling
        }
        if input.syncPhase == .failed || input.lastOutcome == .failed || input.syncCountDriftCheckFailed {
            return .requiresUserAction(.cloudCheckFailed)
        }
        if input.pendingCount > 0 {
            return .pendingLocalChanges
        }
        if input.hasCountDrift {
            return .reconciling
        }
        if input.isCheckingRemoteCounts {
            return .checkingCloud
        }
        if input.baselineStatus == .valid
            && (input.hasAlignedCounts
                || input.lastOutcome == .noWork
                || input.lastOutcome == .succeeded
                || !input.needsRemoteCountVerification) {
            return .upToDate
        }
        if input.baselineStatus == .stale || input.baselineStatus == .incomplete {
            return .reconciling
        }
        if input.needsRemoteCountVerification {
            return .checkingCloud
        }

        switch input.baselineStatus {
        case .valid:
            return .upToDate
        case .absent:
            return .checkingCloud
        case .stale, .incomplete:
            return .reconciling
        case .accountMismatch:
            return .requiresUserAction(.accountMismatch)
        }
    }

    static func isAlignedWithNonBlockingCloudEvent(_ input: LocalDatabaseCloudStatusInput) -> Bool {
        input.isAlignedWithTechnicalCloudEventNote
    }

    static func shouldRequestAutomaticCloudCheck(_ input: LocalDatabaseCloudStatusInput) -> Bool {
        guard input.isSignedIn,
              !input.isAuthFailed,
              input.isLocalSummaryQualified,
              !input.hasLocalStateReadFailure,
              !input.localSummary.isCatalogEmpty,
              input.pendingCount == 0,
              !input.hasAccountDecision,
              !input.hasCatalogConflictAttention,
              !input.isNetworkBlocked,
              !input.isAutomaticWorkActive,
              input.blockingReason == nil,
              input.syncPhase != .failed,
              input.lastOutcome != .failed,
              !input.isCheckingRemoteCounts,
              !input.syncCountDriftCheckFailed else {
            return false
        }
        if input.baselineStatus == .valid && (input.hasAlignedCounts || input.lastOutcome == .noWork || input.lastOutcome == .succeeded) {
            return false
        }
        if input.hasCountDrift {
            return true
        }
        switch input.baselineStatus {
        case .absent, .stale, .incomplete:
            return true
        case .valid, .accountMismatch:
            return false
        }
    }

    private static func userActionReason(for blockReason: SyncBlockReason) -> LocalDatabaseUserActionReason {
        switch blockReason {
        case .authRequired:
            return .signInRequired
        case .networkUnavailable:
            return .cloudPermissionProblem
        case .accountDecisionRequired:
            return .requiresChoice
        case .localStateUnavailable:
            return .localStateUnavailable
        case .deviceNotActive:
            return .cloudPermissionProblem
        }
    }
}

private extension LocalDatabaseCloudStatusInput {
    var isAutomaticWorkActive: Bool {
        hasLiveInvocation && syncPhase.isAutomaticWorkActive
    }

    var isNetworkBlocked: Bool {
        if case .blocked(.networkUnavailable) = syncPhase {
            return true
        }
        if case .blocked(.networkUnavailable)? = lastOutcome {
            return true
        }
        return false
    }

    var blockingReason: SyncBlockReason? {
        if case .blocked(let reason) = syncPhase {
            return reason == .networkUnavailable ? nil : reason
        }
        if case .blocked(let reason)? = lastOutcome {
            return reason == .networkUnavailable ? nil : reason
        }
        return nil
    }

    var isAlignedWithTechnicalCloudEventNote: Bool {
        !hasAccountDecision
            && !hasCatalogConflictAttention
            && pendingCount == 0
            && !hasCountDrift
            && !syncCountDriftCheckFailed
            && baselineStatus == .valid
            && (hasAlignedCounts || !needsRemoteCountVerification)
    }
}

// MARK: - Release automatic sync status surface

private struct SupabaseAutomaticSyncStatusCard: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var authViewModel: SupabaseAuthViewModel
    @State private var isDiagnosticsExpanded = false
    @State private var currentDate = Date()

    private let syncState: SyncState
    private let hasLiveInvocation: Bool
    private let pendingCount: Int
    private let baselineSummary: SupabaseCatalogBaselineDebugSummary
    private let accountSyncDecision: AccountSyncDecision?
    private let reviewAccountDecision: (() -> Void)?
    private let requestAutomaticCloudCheck: (() -> Void)?
    private let requestExplicitRecovery: (() -> Void)?

    init(
        authViewModel: SupabaseAuthViewModel,
        syncState: SyncState,
        hasLiveInvocation: Bool,
        pendingCount: Int,
        baselineSummary: SupabaseCatalogBaselineDebugSummary,
        accountSyncDecision: AccountSyncDecision? = nil,
        reviewAccountDecision: (() -> Void)? = nil,
        requestAutomaticCloudCheck: (() -> Void)? = nil,
        requestExplicitRecovery: (() -> Void)? = nil
    ) {
        self.authViewModel = authViewModel
        self.syncState = syncState
        self.hasLiveInvocation = hasLiveInvocation
        self.pendingCount = pendingCount
        self.baselineSummary = baselineSummary
        self.accountSyncDecision = accountSyncDecision
        self.reviewAccountDecision = reviewAccountDecision
        self.requestAutomaticCloudCheck = requestAutomaticCloudCheck
        self.requestExplicitRecovery = requestExplicitRecovery
    }

    var body: some View {
        let diagnostics = AutomaticSyncDiagnosticsSnapshot(
            syncState: syncState,
            pendingCount: pendingCount,
            baselineSummary: baselineSummary,
            ownerUserID: authViewModel.isSignedIn
                ? authViewModel.sessionInfo?.userID
                : nil,
            now: currentDate
        )
        let progress = progressState
        let isOwnerStoreBlocked = accountSyncDecision != nil
        let isRunning = !isOwnerStoreBlocked
            && hasLiveInvocation && syncState.phase.isSignificantAutomaticWork
        let isStalled = diagnostics.isStalled(isRunning: isRunning, now: currentDate)
            || diagnostics.hasRunningError(isRunning: isRunning, now: currentDate)
        let isTechnicalCloudEventNote = isTechnicalCloudEventNote(diagnostics)
        let canRetry = !isTechnicalCloudEventNote
            && !isOwnerStoreBlocked
            && (syncState.phase == .recoveryRequired
                || isStalled
                || syncState.lastOutcome.isRetryable)
        let visibleProgress = isRunning ? progress.flatMap(SyncStatusPresenter.visibleProgress(from:)) : nil

        VStack(alignment: .leading, spacing: 12) {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: systemImage(isRunning: isRunning, isStalled: isStalled, diagnostics: diagnostics))
                            .foregroundStyle(tint(isRunning: isRunning, isStalled: isStalled, diagnostics: diagnostics))
                            .accessibilityHidden(true)
                        statusTitleAndDetail(isRunning: isRunning, isStalled: isStalled, diagnostics: diagnostics)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .combine)
                    statusBadge(isRunning: isRunning, isStalled: isStalled, diagnostics: diagnostics)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Label {
                    statusTitleAndDetail(isRunning: isRunning, isStalled: isStalled, diagnostics: diagnostics)
                } icon: {
                    Image(systemName: systemImage(isRunning: isRunning, isStalled: isStalled, diagnostics: diagnostics))
                        .foregroundStyle(tint(isRunning: isRunning, isStalled: isStalled, diagnostics: diagnostics))
                }
                .accessibilityElement(children: .combine)

                Spacer(minLength: 8)

                statusBadge(isRunning: isRunning, isStalled: isStalled, diagnostics: diagnostics)
                }
            }

            if isStalled {
                stalledSyncView(diagnostics)
            } else if let visibleProgress {
                CloudSyncProgressInlineView(state: visibleProgress)
            } else if let progress,
                      SyncStatusPresenter.shouldShowFallbackSpinner(
                        isRunning: isRunning,
                        progress: progress
                      ) {
                HStack(spacing: 10) {
                    ProgressView()
                    Text(L("options.supabase.automaticSync.running.inline"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            }

            if dynamicTypeSize.isAccessibilitySize {
                actionRow(canRetry: canRetry)
                    .labelStyle(AccessibleActionLabelStyle())
            } else {
                actionRow(canRetry: canRetry)
            }

            VStack(alignment: .leading, spacing: 8) {
                LabeledContent(
                    L("options.supabase.automaticSync.lastDataSync"),
                    value: lastSuccessText
                )
                LabeledContent(
                    L("options.supabase.automaticSync.cloudEventCheck"),
                    value: cloudEventCheckText(
                        diagnostics: diagnostics,
                        isStalled: isStalled,
                        isTechnicalCloudEventNote: isTechnicalCloudEventNote
                    )
                )
                LabeledContent(
                    L("options.supabase.automaticSync.pendingOutbox"),
                    value: "\(diagnostics.pendingCount)"
                )
            }
            .font(.footnote)

            if isDiagnosticsExpanded {
                diagnosticsView(diagnostics, isRunning: isRunning, isStalled: isStalled)
            }
        }
        .frame(maxWidth: dynamicTypeSize.isAccessibilitySize ? .infinity : nil, alignment: .leading)
        .padding(.vertical, 4)
        .task(id: "\(isRunning)-\(scenePhase)") {
            guard scenePhase == .active else { return }
            currentDate = Date() // Refresh once on foreground, even while idle.
            guard isRunning else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(15)) }
                catch { return }
                guard !Task.isCancelled else { return }
                currentDate = Date()
            }
        }
    }

    private func statusTitleAndDetail(
        isRunning: Bool, isStalled: Bool, diagnostics: AutomaticSyncDiagnosticsSnapshot
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title(isRunning: isRunning, isStalled: isStalled, diagnostics: diagnostics))
                .font(.subheadline)
                .fontWeight(.semibold)
                .fixedSize(horizontal: false, vertical: true)
            Text(detail(isRunning: isRunning, isStalled: isStalled, diagnostics: diagnostics))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var progressState: CloudSyncProgressState? {
        guard syncState.phase.isAutomaticWorkActive else { return nil }
        let progress = syncState.progress
        return CloudSyncProgressState.running(
            phase: syncState.phase.cloudProgressPhase,
            domain: nil,
            current: progress?.current,
            total: progress?.total,
            message: rawPhaseText,
            detailMessage: L("options.supabase.automaticSync.progress.detail"),
            startedAt: syncState.startedAt,
            now: syncState.lastProgressAt ?? Date(),
            canCancel: false,
            isBlockingApply: false,
            allowsLocalWork: true
        )
    }

    private var lastSuccessText: String {
        guard !syncState.phase.isAutomaticWorkActive,
              let verifiedAt = syncState.lastVerifiedAt else {
            return L("options.supabase.automaticSync.lastSuccess.none")
        }
        return verifiedAt.formatted(date: .abbreviated, time: .shortened)
    }

    private var rawPhaseText: String {
        if accountSyncDecision != nil {
            return L("options.supabase.automaticSync.phase.ownerStoreReview")
        }
        if authViewModel.isTransitioning {
            return L("options.supabase.automaticSync.phase.resolvingAccount")
        }
        switch syncState.phase {
        case .checking:
            return L("options.supabase.automaticSync.phase.checkingCloud")
        case .pushing:
            return L("options.supabase.automaticSync.phase.pushingPending")
        case .pullingEvents:
            return L("options.supabase.automaticSync.phase.pullingEvents")
        case .reconciling:
            return L("options.supabase.automaticSync.phase.reconciling")
        case .recoveryRequired:
            return L("options.supabase.automaticSync.phase.recoveryRequired")
        case .blocked(.authRequired):
            return L("options.supabase.automaticSync.phase.resolvingAccount")
        case .blocked(.deviceNotActive):
            return L("options.supabase.automaticSync.phase.resolvingDevice")
        case .blocked:
            return L("options.supabase.automaticSync.phase.blocked")
        case .failed:
            return L("options.supabase.automaticSync.phase.failed")
        case .idle:
            return L("options.supabase.automaticSync.phase.completed")
        }
    }

    private func cloudEventCheckText(
        diagnostics: AutomaticSyncDiagnosticsSnapshot,
        isStalled: Bool,
        isTechnicalCloudEventNote: Bool
    ) -> String {
        if isStalled {
            return L("options.supabase.automaticSync.phase.stalled")
        }
        if isTechnicalCloudEventNote,
           !syncState.phase.isAutomaticWorkActive {
            return L("options.supabase.automaticSync.cloudEventCheck.pending")
        }
        return rawPhaseText
    }

    private func isTechnicalCloudEventNote(_ diagnostics: AutomaticSyncDiagnosticsSnapshot) -> Bool {
        diagnostics.cloudEventsIncompleteWithAlignedCatalog
            && pendingCount == 0
            && diagnostics.deviceIsActiveAndWritable
    }

    private func title(
        isRunning: Bool,
        isStalled: Bool,
        diagnostics: AutomaticSyncDiagnosticsSnapshot
    ) -> String {
        if let reason = ownerStoreReviewReason {
            return L(ownerStoreTitleKey(for: reason))
        }
        if isStalled {
            return L("options.supabase.automaticSync.stalled.title")
        }
        if isRunning {
            return L("options.supabase.automaticSync.running.title")
        }
        guard authViewModel.isSignedIn else {
            return L("options.supabase.automaticSync.signedOut.title")
        }
        if isTechnicalCloudEventNote(diagnostics) {
            return L("options.supabase.automaticSync.cloudEventsIncomplete.title")
        }
        switch syncState.lastOutcome {
        case .failed:
            return L("options.supabase.automaticSync.failed.title")
        case .blocked:
            return L("options.supabase.automaticSync.blocked.title")
        case .scheduledRetry:
            return L("options.supabase.automaticSync.retry.title")
        case .busy:
            return L("options.supabase.automaticSync.busy.title")
        case .cancelled:
            return L("options.supabase.automaticSync.cancelled.title")
        case .succeeded, .noWork, .none:
            break
        }
        return L("options.supabase.automaticSync.active.title")
    }

    private func detail(
        isRunning: Bool,
        isStalled: Bool,
        diagnostics: AutomaticSyncDiagnosticsSnapshot
    ) -> String {
        if let reason = ownerStoreReviewReason {
            return L(ownerStoreDetailKey(for: reason))
        }
        if isStalled {
            return L("options.supabase.automaticSync.stalled.detail")
        }
        if isRunning {
            return L("options.supabase.automaticSync.running.detail")
        }
        guard authViewModel.isSignedIn else {
            return L("options.supabase.automaticSync.signedOut.detail")
        }
        if isTechnicalCloudEventNote(diagnostics) {
            return L("options.supabase.automaticSync.cloudEventsIncomplete.detail")
        }
        switch syncState.lastOutcome {
        case .failed:
            return L("options.supabase.automaticSync.failed.detail")
        case .blocked:
            return L("options.supabase.automaticSync.blocked.detail")
        case .scheduledRetry:
            return L("options.supabase.automaticSync.retry.detail")
        case .busy:
            return L("options.supabase.automaticSync.busy.detail")
        case .cancelled:
            return L("options.supabase.automaticSync.cancelled.detail")
        case .noWork where baselineSummary.status == .valid:
            return L("options.supabase.automaticSync.noWork.detail")
        case .noWork, .succeeded, .none:
            break
        }
        if pendingCount > 0 {
            return L("options.supabase.automaticSync.pending.detail")
        }
        switch baselineSummary.status {
        case .valid:
            return L("options.supabase.automaticSync.active.detail")
        case .absent:
            return L("options.supabase.automaticSync.bootstrap.detail")
        case .stale, .accountMismatch, .incomplete:
            return L("options.supabase.automaticSync.actionNeeded.detail")
        }
    }

    private func systemImage(
        isRunning: Bool,
        isStalled: Bool,
        diagnostics: AutomaticSyncDiagnosticsSnapshot
    ) -> String {
        if accountSyncDecision != nil {
            return "hand.raised.fill"
        }
        if !authViewModel.isSignedIn {
            return "icloud.slash"
        }
        if isStalled {
            return "exclamationmark.arrow.triangle.2.circlepath"
        }
        if isRunning {
            return "arrow.triangle.2.circlepath.icloud"
        }
        if pendingCount > 0 {
            return "icloud.and.arrow.up"
        }
        if isTechnicalCloudEventNote(diagnostics) {
            return "icloud"
        }
        switch baselineSummary.status {
        case .valid:
            return "checkmark.seal.fill"
        case .absent:
            return "icloud"
        case .stale, .accountMismatch, .incomplete:
            return "exclamationmark.icloud"
        }
    }

    private func tint(
        isRunning: Bool,
        isStalled: Bool,
        diagnostics: AutomaticSyncDiagnosticsSnapshot
    ) -> Color {
        if accountSyncDecision != nil {
            return .red
        }
        if !authViewModel.isSignedIn {
            return .secondary
        }
        if isStalled {
            return .orange
        }
        if isRunning {
            return .accentColor
        }
        if pendingCount > 0 {
            return .orange
        }
        if isTechnicalCloudEventNote(diagnostics) {
            return .blue
        }
        switch syncState.lastOutcome {
        case .failed, .blocked:
            return .red
        case .scheduledRetry, .busy:
            return .orange
        case .cancelled:
            return .secondary
        case .noWork, .succeeded, .none:
            break
        }
        switch baselineSummary.status {
        case .valid:
            return .green
        case .absent:
            return .secondary
        case .stale, .accountMismatch, .incomplete:
            return .orange
        }
    }

    @ViewBuilder
    private func statusBadge(
        isRunning: Bool,
        isStalled: Bool,
        diagnostics: AutomaticSyncDiagnosticsSnapshot
    ) -> some View {
        HStack(spacing: 4) {
            Image(systemName: statusBadgeSystemImage(isRunning: isRunning, isStalled: isStalled, diagnostics: diagnostics))
                .imageScale(.small)
            Text(statusBadgeText(isRunning: isRunning, isStalled: isStalled, diagnostics: diagnostics))
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                .fixedSize(horizontal: false, vertical: dynamicTypeSize.isAccessibilitySize)
        }
        .font(.caption)
        .fontWeight(.medium)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Color.secondary.opacity(0.10), in: Capsule())
        .accessibilityElement(children: .combine)
    }

    private func statusBadgeText(
        isRunning: Bool,
        isStalled: Bool,
        diagnostics: AutomaticSyncDiagnosticsSnapshot
    ) -> String {
        if accountSyncDecision != nil {
            return L("options.supabase.automaticSync.badge.review")
        }
        if !authViewModel.isSignedIn {
            return L("options.supabase.automaticSync.badge.signedOut")
        }
        if isStalled {
            return L("options.supabase.automaticSync.badge.stalled")
        }
        if isRunning {
            return L("options.supabase.automaticSync.badge.running")
        }
        if isTechnicalCloudEventNote(diagnostics) {
            return L("options.supabase.automaticSync.badge.cloudEventsIncomplete")
        }
        switch syncState.lastOutcome {
        case .failed:
            return L("options.supabase.automaticSync.badge.failed")
        case .blocked:
            return L("options.supabase.automaticSync.badge.blocked")
        case .scheduledRetry:
            return L("options.supabase.automaticSync.badge.retry")
        case .busy:
            return L("options.supabase.automaticSync.badge.busy")
        case .cancelled:
            return L("options.supabase.automaticSync.badge.cancelled")
        case .noWork where baselineSummary.status == .valid:
            return L("options.supabase.automaticSync.badge.noWork")
        case .noWork, .succeeded, .none:
            break
        }
        if pendingCount > 0 {
            return L("options.supabase.automaticSync.badge.pending")
        }
        switch baselineSummary.status {
        case .valid:
            return L("options.supabase.automaticSync.badge.active")
        case .absent:
            return L("options.supabase.automaticSync.badge.scheduled")
        case .stale, .accountMismatch, .incomplete:
            return L("options.supabase.automaticSync.badge.actionNeeded")
        }
    }

    private func statusBadgeSystemImage(
        isRunning: Bool,
        isStalled: Bool,
        diagnostics: AutomaticSyncDiagnosticsSnapshot
    ) -> String {
        if accountSyncDecision != nil {
            return "hand.raised.fill"
        }
        if !authViewModel.isSignedIn {
            return "person.crop.circle.badge.exclamationmark"
        }
        if isStalled {
            return "exclamationmark.triangle"
        }
        if isRunning {
            return "arrow.triangle.2.circlepath"
        }
        if isTechnicalCloudEventNote(diagnostics) {
            return "info.circle"
        }
        switch syncState.lastOutcome {
        case .failed:
            return "exclamationmark.triangle.fill"
        case .blocked:
            return "hand.raised.fill"
        case .scheduledRetry:
            return "clock.arrow.circlepath"
        case .busy:
            return "hourglass"
        case .cancelled:
            return "xmark.circle"
        case .noWork where baselineSummary.status == .valid:
            return "checkmark.circle"
        case .noWork, .succeeded, .none:
            break
        }
        if pendingCount > 0 {
            return "clock"
        }
        switch baselineSummary.status {
        case .valid:
            return "checkmark"
        case .absent:
            return "calendar.badge.clock"
        case .stale, .accountMismatch, .incomplete:
            return "exclamationmark.triangle"
        }
    }

    // A bordered button can compress the title to two lines even when
    // the actions are stacked. Let the title use the full available height.
    private struct AccessibleActionLabelStyle: LabelStyle {
        func makeBody(configuration: Configuration) -> some View {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                configuration.icon.accessibilityHidden(true)
                configuration.title
                    .lineLimit(nil)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private func actionRow(canRetry: Bool) -> some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: 8))
        layout {
            if accountSyncDecision != nil, let reviewAccountDecision {
                Button {
                    reviewAccountDecision()
                } label: {
                    Label(L("options.accountDecision.review"), systemImage: "checkmark.shield")
                }
                .buttonStyle(.borderedProminent)
            }

            if canRetry {
                if syncState.phase == .recoveryRequired,
                   let requestExplicitRecovery {
                    Button {
                        requestExplicitRecovery()
                    } label: {
                        Label(L("options.supabase.automaticSync.action.retry"), systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.bordered)
                } else if let requestAutomaticCloudCheck {
                    Button {
                        requestAutomaticCloudCheck()
                    } label: {
                        Label(L("options.supabase.automaticSync.action.retry"), systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.bordered)
                }

                if let requestAutomaticCloudCheck {
                    Button {
                        requestAutomaticCloudCheck()
                    } label: {
                        Label(L("options.supabase.automaticSync.action.checkAgain"), systemImage: "icloud.and.arrow.down")
                    }
                    .buttonStyle(.bordered)
                }
            }

            Button {
                isDiagnosticsExpanded.toggle()
            } label: {
                Label(
                    isDiagnosticsExpanded
                        ? L("options.supabase.automaticSync.action.hideDiagnostics")
                        : L("options.supabase.automaticSync.action.diagnostics"),
                    systemImage: "list.bullet.rectangle"
                )
            }
            .buttonStyle(.bordered)
        }
        .font(.caption)
    }

    private var ownerStoreReviewReason: OwnerStoreBindingReviewReason? {
        guard case .promptOwnerStoreReview(let reason)? = accountSyncDecision?.action else {
            return accountSyncDecision == nil ? nil : .bindingMetadataMismatch
        }
        return reason
    }

    private func ownerStoreTitleKey(for reason: OwnerStoreBindingReviewReason) -> String {
        switch reason {
        case .unboundDirty:
            return "options.accountDecision.unboundDirty.title"
        case .accountMismatch:
            return "options.accountDecision.accountMismatch.title"
        case .shopMismatch:
            return "options.accountDecision.shopMismatch.title"
        case .bindingMetadataMismatch, .replacementInterrupted:
            return "options.accountDecision.bindingRepair.title"
        case .localStateUnavailable:
            return "options.accountDecision.localStateUnavailable.title"
        case .shopContextUnavailable:
            return "options.accountDecision.shopContextUnavailable.title"
        }
    }

    private func ownerStoreDetailKey(for reason: OwnerStoreBindingReviewReason) -> String {
        switch reason {
        case .unboundDirty:
            return "options.accountDecision.unboundDirty.detail"
        case .accountMismatch:
            return "options.accountDecision.accountMismatch.detail"
        case .shopMismatch:
            return "options.accountDecision.shopMismatch.detail"
        case .bindingMetadataMismatch, .replacementInterrupted:
            return "options.accountDecision.bindingRepair.detail"
        case .localStateUnavailable:
            return "options.accountDecision.localStateUnavailable.detail"
        case .shopContextUnavailable:
            return "options.accountDecision.shopContextUnavailable.detail"
        }
    }

    private func stalledSyncView(_ diagnostics: AutomaticSyncDiagnosticsSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                Text(L("options.supabase.automaticSync.stalled.inline"))
                    .font(.footnote.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(
                String(
                    format: L("options.supabase.automaticSync.stalled.lastProgress"),
                    diagnostics.lastProgressText
                )
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func diagnosticsView(
        _ diagnostics: AutomaticSyncDiagnosticsSnapshot,
        isRunning: Bool,
        isStalled: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            diagnosticRow(L("options.supabase.automaticSync.diagnostics.startedAt"), diagnostics.startedText)
            diagnosticRow(L("options.supabase.automaticSync.diagnostics.lastProgressAt"), diagnostics.lastProgressText)
            diagnosticRow(L("options.supabase.automaticSync.diagnostics.account"), diagnostics.accountHashText)
            diagnosticRow(L("options.supabase.automaticSync.diagnostics.deviceStatus"), diagnostics.deviceStatusText)
            diagnosticRow(L("options.supabase.automaticSync.diagnostics.cloudEvents"), diagnostics.cloudEventsText)
            diagnosticRow(L("options.supabase.automaticSync.diagnostics.shopSource"), diagnostics.shopSourceText)
            diagnosticRow(L("options.supabase.automaticSync.diagnostics.storeScope"), diagnostics.storeScopeText)
            diagnosticRow(L("options.supabase.automaticSync.diagnostics.retryCount"), "\(diagnostics.retryCount)")
            diagnosticRow(
                lastErrorLabel(isRunning: isRunning, isStalled: isStalled, diagnostics: diagnostics),
                diagnostics.lastErrorText
            )
            if isTechnicalCloudEventNote(diagnostics),
               diagnostics.hasLastError {
                diagnosticRow(
                    L("options.supabase.automaticSync.diagnostics.note"),
                    L("options.supabase.automaticSync.diagnostics.previousErrorNonBlocking")
                )
            }
        }
        .font(.caption)
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func diagnosticRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text(value)
                .multilineTextAlignment(.trailing)
                .lineLimit(2)
        }
    }

    private func lastErrorLabel(
        isRunning: Bool,
        isStalled: Bool,
        diagnostics: AutomaticSyncDiagnosticsSnapshot
    ) -> String {
        guard diagnostics.hasLastError else {
            return L("options.supabase.automaticSync.diagnostics.lastError")
        }
        if isRunning || isStalled || syncState.phase == .failed {
            return L("options.supabase.automaticSync.diagnostics.lastError")
        }
        switch syncState.lastOutcome {
        case .failed, .blocked, .scheduledRetry:
            return L("options.supabase.automaticSync.diagnostics.lastError")
        case .busy, .cancelled, .noWork, .succeeded, .none:
            return L("options.supabase.automaticSync.diagnostics.previousLastError")
        }
    }
}

struct AutomaticSyncDiagnosticsSnapshot {
    private static let staleInterval: TimeInterval = 60
    private static let runningErrorInterval: TimeInterval = 30

    let startedAt: Date?
    let lastProgressAt: Date?
    let accountHash: String?
    let storeScope: String?
    let shopSource: String?
    let deviceStatus: String?
    let deviceCanWrite: Bool
    let pendingCount: Int
    let retryCount: Int
    let lastError: String?
    let errorObservedAt: Date?
    let cloudEventsIncompleteWithAlignedCatalog: Bool

    init(
        syncState: SyncState,
        pendingCount: Int,
        baselineSummary: SupabaseCatalogBaselineDebugSummary,
        ownerUserID: UUID? = nil,
        defaults: UserDefaults = .standard,
        now: Date = Date()
    ) {
        let fallbackStartedAt = Self.date(
            defaults,
            keys: [
                "sync.runtime.orchestrator.activeStartedAt",
                "sync.runtime.orchestrator.lastDecisionAt",
                "sync.runtime.incremental.lastAttemptAt"
            ]
        )
        let fallbackProgressAt = Self.date(
            defaults,
            keys: [
                "sync.runtime.orchestrator.lastProgressAt",
                "sync.runtime.incremental.lastAttemptAt",
                "sync.runtime.automatic.recovery.lastStartedAt"
            ]
        )
        let scope = Self.accountAndStoreScope(defaults, ownerUserID: ownerUserID)
        self.startedAt = syncState.startedAt ?? fallbackStartedAt
        self.lastProgressAt = syncState.lastProgressAt ?? fallbackProgressAt ?? syncState.startedAt ?? fallbackStartedAt
        self.accountHash = scope.accountHash
        self.storeScope = scope.storeScope
        self.shopSource = scope.shopSource
        self.deviceStatus = defaults.string(forKey: "sync.runtime.device.status")
        self.deviceCanWrite = defaults.bool(forKey: "sync.runtime.device.canWrite")
        self.pendingCount = pendingCount
        self.retryCount = defaults.integer(forKey: "sync.runtime.incremental.attemptWindow.count")
        // The immutable envelope joins the originating scope, outcome and
        // completion time. Raw legacy diagnostics cannot supply current facts.
        let observation = SyncStateStore.currentRunObservation(defaults: defaults, ownerUserID: ownerUserID)
        self.lastError = observation?.currentError
        self.errorObservedAt = observation?.errorObservedAt
        self.cloudEventsIncompleteWithAlignedCatalog = Self.cloudEventsIncompleteWithAlignedCatalog(
            defaults: defaults,
            lastError: lastError,
            blockReason: observation?.blockReason
        )

        _ = baselineSummary
    }

    func isStalled(isRunning: Bool, now: Date = Date()) -> Bool {
        guard isRunning,
              let lastProgressAt else {
            return false
        }
        return now.timeIntervalSince(lastProgressAt) >= Self.staleInterval
    }

    func hasRunningError(isRunning: Bool, now: Date = Date()) -> Bool {
        guard isRunning,
              let lastError,
              !lastError.isEmpty,
              let lastProgressAt else {
            return false
        }
        return now.timeIntervalSince(lastProgressAt) >= Self.runningErrorInterval
    }

    var startedText: String {
        Self.format(startedAt)
    }

    var lastProgressText: String {
        Self.format(lastProgressAt)
    }

    var accountHashText: String {
        accountHash ?? L("options.supabase.automaticSync.diagnostics.unavailable")
    }

    var shopSourceText: String {
        shopSource ?? L("options.supabase.automaticSync.diagnostics.unavailable")
    }

    var deviceStatusText: String {
        guard let deviceStatus,
              !deviceStatus.isEmpty else {
            return L("options.supabase.automaticSync.diagnostics.unavailable")
        }
        return deviceCanWrite ? "\(deviceStatus) / can write" : deviceStatus
    }

    var deviceIsActiveAndWritable: Bool {
        guard deviceCanWrite,
              let deviceStatus,
              !deviceStatus.isEmpty else {
            return false
        }
        return deviceStatus.localizedCaseInsensitiveContains("active")
    }

    var storeScopeText: String {
        storeScope ?? L("options.supabase.automaticSync.diagnostics.unavailable")
    }

    var lastErrorText: String {
        guard let lastError,
              !lastError.isEmpty else {
            return L("options.supabase.automaticSync.diagnostics.none")
        }
        let redactedError = Self.redacted(lastError)
        guard let observedAt = errorObservedAt else {
            return redactedError
        }
        return String(
            format: L("options.supabase.automaticSync.diagnostics.errorObserved"),
            redactedError,
            Self.formatShort(observedAt)
        )
    }

    var hasLastError: Bool {
        lastError.map { !$0.isEmpty } ?? false
    }

    var cloudEventsText: String {
        cloudEventsIncompleteWithAlignedCatalog
            ? L("options.supabase.automaticSync.diagnostics.cloudEvents.incompleteAligned")
            : L("options.supabase.automaticSync.diagnostics.cloudEvents.ok")
    }

    private static func format(_ date: Date?) -> String {
        guard let date else {
            return L("options.supabase.automaticSync.diagnostics.unavailable")
        }
        return date.formatted(date: .abbreviated, time: .standard)
    }

    private static func formatShort(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .shortened)
    }

    private static func date(_ defaults: UserDefaults, keys: [String]) -> Date? {
        for key in keys {
            let value = defaults.double(forKey: key)
            if value > 0 {
                return Date(timeIntervalSince1970: value)
            }
        }
        return nil
    }

    private static func string(_ defaults: UserDefaults, keys: [String]) -> String? {
        for key in keys {
            guard let value = defaults.string(forKey: key),
                  !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                continue
            }
            return value
        }
        return nil
    }

    private static func cloudEventsIncompleteWithAlignedCatalog(
        defaults: UserDefaults,
        lastError: String?,
        blockReason: String?
    ) -> Bool {
        let hasLastError = lastError.map { !$0.isEmpty } ?? false
        let hasCloudEventFailure = blockReason == "networkUnavailable"
            || hasLastError
        guard hasCloudEventFailure else { return false }
        return alignedReconcileCounts(defaults)
    }

    private static func alignedReconcileCounts(_ defaults: UserDefaults) -> Bool {
        let fields = [
            "products",
            "suppliers",
            "categories",
            "productPrices",
            "historySessions"
        ]
        var hasPositiveCount = false
        for field in fields {
            let local = defaults.integer(forKey: "sync.runtime.reconcile.local.\(field)")
            let remote = defaults.integer(forKey: "sync.runtime.reconcile.remote.\(field)")
            guard local == remote else { return false }
            hasPositiveCount = hasPositiveCount || local > 0 || remote > 0
        }
        return hasPositiveCount
    }

    private static func accountAndStoreScope(
        _ defaults: UserDefaults,
        ownerUserID: UUID?
    ) -> (accountHash: String?, storeScope: String?, shopSource: String?) {
        guard let ownerUserID else { return (nil, nil, nil) }
        let accountHash = AccountBindingStore.accountHash(for: ownerUserID)
        guard defaults.string(forKey: "mobile.shopContext.activeAccountHash.v1") == accountHash else {
            return (nil, nil, nil)
        }
        let selectedStore = SelectedShopStore(defaults: defaults)
        guard selectedStore.isResolutionReady(accountHash: accountHash),
              let selected = selectedStore.selectedShop(accountHash: accountHash) else {
            return (shortHash(accountHash), nil, nil)
        }
        let linked = LinkedShop(
            shopID: selected.shopID,
            code: selected.code,
            name: selected.name,
            role: selected.role,
            status: selected.status,
            selectable: selected.selectable,
            canWrite: selected.canWrite
        )
        guard linked.isValidSelection else { return (shortHash(accountHash), nil, nil) }
        // Display the authenticated, resolved selection; this is not a write
        // authorization check. Do not capture a lease/create a device ID here.
        return (shortHash(accountHash), shortStoreScope(selected.localStoreIdentity.rawValue), linked.name)
    }

    private static func shortHash(_ value: String) -> String {
        guard !value.isEmpty else { return value }
        let prefix = String(value.prefix(12))
        return value.count > 12 ? "\(prefix)..." : prefix
    }

    private static func shortStoreScope(_ value: String) -> String {
        guard value != "anonymous" else { return value }
        return shortHash(value)
    }

    private static func redacted(_ value: String) -> String {
        let compact = value
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard compact.count > 80 else { return compact }
        return "\(compact.prefix(80))..."
    }
}

private extension Optional where Wrapped == SyncOutcome {
    var isRetryable: Bool {
        switch self {
        case .some(.failed), .some(.scheduledRetry), .some(.busy):
            return true
        case .some(.blocked(let reason)):
            return reason == .networkUnavailable || reason == .deviceNotActive
        case .some(.cancelled), .some(.noWork), .some(.succeeded), .none:
            return false
        }
    }
}


private struct CloudSyncProgressInlineView: View {
    let state: CloudSyncProgressState

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(state.message)
                    .font(.footnote.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 8)

                if let countText = state.countText {
                    Text(countText)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            if let percentage = state.percentage {
                ProgressView(value: percentage)
                    .progressViewStyle(.linear)
            } else if state.isActive {
                ProgressView()
                    .controlSize(.small)
            }

            if let detail = state.detailMessage,
               !detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Header di sezione con icona rotonda

struct SectionHeader: View {
    let title: String
    let systemImage: String

    var body: some View {
        Label {
            Text(title)
                .font(.headline)
        } icon: {
            ZStack {
                Circle()
                    .fill(Color.accentColor.opacity(0.15))
                    .frame(width: 28, height: 28)
                Image(systemName: systemImage)
                    .font(.subheadline)
                    // QUI il fix: usiamo Color.accentColor invece di .accentColor
                    .foregroundStyle(Color.accentColor)
            }
        }
    }
}

// MARK: - Riga singola “radio” con descrizione

struct OptionRow: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let title: String
    let subtitle: String?
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        let usesAccessibilityStack = dynamicTypeSize.isAccessibilitySize
        let rowLayout = usesAccessibilityStack
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: 12))
        let headingLayout = usesAccessibilityStack
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
            : AnyLayout(HStackLayout(spacing: 6))
        return Button(action: action) {
            rowLayout {
                VStack(alignment: .leading, spacing: 2) {
                    headingLayout {
                        Text(title)
                            .font(.body)
                            .fontWeight(isSelected ? .semibold : .regular)

                        if isSelected {
                            Text(L("options.option.current"))
                                .font(.caption2)
                                .fixedSize(horizontal: false, vertical: usesAccessibilityStack)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(
                                    Capsule()
                                        .fill(Color.accentColor.opacity(0.16))
                                )
                        }
                    }

                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }

                if !usesAccessibilityStack { Spacer() }

                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    // Altro fix: usiamo Color.accentColor / Color.secondary
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                    .frame(maxWidth: usesAccessibilityStack ? .infinity : nil, alignment: .trailing)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}


// MARK: - Preview

#Preview {
    NavigationStack {
        OptionsView(syncStateStore: SyncStateStore())
    }
    .environmentObject(SupabaseAuthViewModel(authService: nil))
    .environmentObject(ShopContextStore())
    .environmentObject(SyncStoreGenerationController.ephemeral())
    .environmentObject(ProductImageStore(service: nil))
    .modelContainer(
        for: [
            Product.self,
            Supplier.self,
            ProductCategory.self,
            HistoryEntry.self,
            ProductPrice.self,
            SupabaseCatalogBaselineRun.self,
            SupabaseCatalogBaselineRecord.self,
            SyncEventOutboxEntry.self,
            LocalPendingChange.self
        ],
        inMemory: true
    )
}

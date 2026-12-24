import Auth
import Observation
import Supabase
import SwiftUI
import SwiftData

@Observable
private final class RootTabSelection {
    var value: Int

    init(initialTab: Int) {
        value = initialTab
    }
}

@main
struct iOSMerchandiseControlApp: App {
    @StateObject private var supabaseAuthViewModel: SupabaseAuthViewModel
    // Come per la vetrina, la scena conserva l'istanza. Le viste che
    // leggono le immagini ne osservano le revisioni tramite EnvironmentObject.
    @State private var productImageStore: ProductImageStore
    // Own the stable reference without observing list/filter publications at
    // the App scene. Database and editors observe it through EnvironmentObject.
    @State private var storefrontAuthoringStore: StorefrontAuthoringStore
    @StateObject private var storeBootstrap: SyncStoreBootstrap
    @StateObject private var excelSession: ExcelSessionViewModel
    @StateObject private var workbookPreparation: LocalWorkbookPreparation
    @StateObject private var foregroundActivityCenter: ForegroundCloudWorkflowActivityCenter
    @State private var tabSelection: RootTabSelection
    @StateObject private var localAuthorizationRevisionState = LocalAuthorizationRevisionState()
    @StateObject private var localRootPresentationState: LocalRootPresentationState
    private let supabaseTransportClient: SupabaseTransportClient?
    private let supabasePullPreviewService: SupabasePullPreviewService?
    private let syncEventOutboxDrainRecorder: (any SyncEventRecording)?
    private let syncEventSignalWatcher: SupabaseSyncEventSignalWatcher?
    private let shopDeviceRegistrationService: ShopDeviceRegistrationService?

    init() {
        #if DEBUG
        Task144RootObservation.performanceEntry() // TASK145_PERF first measurable app entry
        if ProcessInfo.processInfo.environment["TASK146_B2_DOMAIN_UI"] == "cache" {
            Task144RootObservation.recordCachedCatalogPhase("app-init-entry")
            NSLog("TASK146_B2_COST39 phase.app-init-entry uptime_ns.%llu", DispatchTime.now().uptimeNanoseconds)
        }
        if Self.task141ResetUIStateRequested {
            Self.resetTask141UIState()
        }
        let controlledRoot = Task144LocalAvailabilityRootFixture.current
        if ProcessInfo.processInfo.environment["TASK146_B2_DOMAIN_UI"] == "cache" {
            Task144RootObservation.recordCachedCatalogPhase("fixture-return")
            NSLog("TASK146_B2_COST39 phase.fixture-return uptime_ns.%llu", DispatchTime.now().uptimeNanoseconds)
        }
        let isTask138VisualHarness = Self.task138ProductImageVisualState != nil
        let isTask139AtomicCrashHarness = Self.task139AtomicCrashHarnessRequested
        let isTask139PreboundHarness = Self.task139PreboundHarnessRequested
        let isTask140UITest = Self.task140UITestRequested
        #else
        let isTask138VisualHarness = false
        let isTask139AtomicCrashHarness = false
        let isTask139PreboundHarness = false
        let isTask140UITest = false
        #endif
        let initialTab = ContentView.initialSelectedTab()
        _tabSelection = State(initialValue: RootTabSelection(initialTab: initialTab))
        let dependencies: SupabaseAppDependencies
        let bootstrap: SyncStoreBootstrap
        let normalDependencies = { () -> (SupabaseAppDependencies, SyncStoreBootstrap) in
            let hosted = Self.isRunningHostedXCTest || isTask138VisualHarness
                || isTask139AtomicCrashHarness || isTask139PreboundHarness || isTask140UITest
            return (hosted ? Self.makeHostedXCTestDependencies() : Self.makeSupabaseDependencies(),
                    hosted ? SyncStoreBootstrap(opened: SyncStoreGenerationController.ephemeral()) : SyncStoreBootstrap.shared)
        }
        #if DEBUG
        if let controlledRoot {
            dependencies = SupabaseAppDependencies(authViewModel: controlledRoot.authViewModel,
                supabaseTransportClient: nil, pullPreviewService: nil, syncEventOutboxDrainRecorder: nil,
                syncEventSignalWatcher: nil, shopDeviceRegistrationService: nil,
                productImageStore: ProductImageStore(service: nil),
                storefrontAuthoringStore: StorefrontAuthoringStore(service: nil))
            bootstrap = SyncStoreBootstrap(opened: controlledRoot.controller)
        } else {
            (dependencies, bootstrap) = normalDependencies()
        }
        #else
        (dependencies, bootstrap) = normalDependencies()
        #endif
        let productImageStore = dependencies.productImageStore
        let localPresentation = LocalRootPresentationState()
        let excelSession = ExcelSessionViewModel()
        let preparation = LocalWorkbookPreparation()
        _excelSession = StateObject(wrappedValue: excelSession)
        _workbookPreparation = StateObject(wrappedValue: preparation)
        _foregroundActivityCenter = StateObject(wrappedValue: ForegroundCloudWorkflowActivityCenter())
        _localRootPresentationState = StateObject(wrappedValue: localPresentation)
        _supabaseAuthViewModel = StateObject(wrappedValue: dependencies.authViewModel)
        _productImageStore = State(initialValue: productImageStore)
        _storefrontAuthoringStore = State(initialValue: dependencies.storefrontAuthoringStore)
        _storeBootstrap = StateObject(wrappedValue: bootstrap)
        let shouldScheduleBackground = !Self.isRunningHostedXCTest && !isTask138VisualHarness
            && !isTask139AtomicCrashHarness && !isTask139PreboundHarness && !isTask140UITest
        #if DEBUG
        let ordinaryRoot = shouldScheduleBackground && controlledRoot == nil
        #else
        let ordinaryRoot = shouldScheduleBackground
        #endif
        // Registration remains during launch; the handler joins this same opener if invoked early.
        if ordinaryRoot { SyncBackgroundTaskScheduler.shared.register() }
        #if DEBUG
        let qualifiesCachedLocalReadsEarly = ordinaryRoot || (controlledRoot != nil
            && (ProcessInfo.processInfo.environment["TASK146_B2_DOMAIN_UI"] == "cache"
                || Task145PerformanceConfiguration.measures))
        #else
        let qualifiesCachedLocalReadsEarly = ordinaryRoot
        #endif
        bootstrap.observeOpened { [weak productImageStore, weak localPresentation, weak excelSession,
                                   weak auth = dependencies.authViewModel] controller in
            if ordinaryRoot {
                controller.authenticatedLocalOwner = { [weak auth] in
                    guard let auth, auth.isSignedIn else { return nil }
                    return auth.localMutationOwnerUserID
                }
            }
            localPresentation?.advanceStoreGeneration(presentationID: controller.presentationID)
            productImageStore?.advanceStoreGeneration(presentationID: controller.presentationID)
            controller.setPresentationBoundaryObserver { [weak productImageStore, weak localPresentation, weak excelSession] presentationID in
                excelSession?.schedulePersistedEntryWithdrawal()
                localPresentation?.advanceStoreGeneration(presentationID: presentationID)
                productImageStore?.advanceStoreGeneration(presentationID: presentationID)
            }
            #if DEBUG
            Task144RootObservation.recordCachedCatalogPhase("store-opened")
            #endif
            // A cached SDK owner is already available before the first SwiftUI
            // appearance. Start the existing guarded reader while that UI lays
            // out; later root requests coalesce or see the same completed proof.
            if qualifiesCachedLocalReadsEarly, controller.loadFailureCode == nil,
               let owner = auth?.localMutationOwnerUserID,
               let manifest = controller.activeManifest,
               manifest.accountHash == AccountBindingStore.accountHash(for: owner),
               let shop = SelectedShopStore().selectedShop(accountHash: manifest.accountHash),
               shop.shopID == manifest.shopID, shop.localStoreIdentity == manifest.storeIdentity {
                #if DEBUG
                Task144RootObservation.recordCachedCatalogPhase("early-cache-start")
                #endif
                controller.preferLocalReadDomain(initialTab == 2 ? .sessions : .catalog)
                controller.startLocalBodyQualification(ownerUserID: owner, allowsCachedStartupRead: true)
            }
            #if DEBUG
            Task144RootObservation.recordCachedCatalogPhase("early-cache-return")
            #endif
            if ordinaryRoot, controller.loadFailureCode == nil {
                SyncBackgroundTaskScheduler.shared.schedule(reason: .appLaunch)
            }
        }
        supabaseTransportClient = dependencies.supabaseTransportClient
        supabasePullPreviewService = dependencies.pullPreviewService
        syncEventOutboxDrainRecorder = dependencies.syncEventOutboxDrainRecorder
        syncEventSignalWatcher = dependencies.syncEventSignalWatcher
        shopDeviceRegistrationService = dependencies.shopDeviceRegistrationService
        #if DEBUG
        if isTask140UITest && Self.task141ResetUIStateRequested {
            // The editor requires the real recovered store. Submit its
            // idempotent preparation as soon as the dependencies are wired,
            // concurrently with the first scene instead of after its layout.
            controlledRoot?.prepareIfNeeded()
        }
        if ProcessInfo.processInfo.environment["TASK146_B2_DOMAIN_UI"] == "cache" {
            controlledRoot?.prepareIfNeeded()
            Task144RootObservation.recordCachedCatalogPhase("app-init-return")
            NSLog("TASK146_B2_COST39 phase.app-init-return uptime_ns.%llu", DispatchTime.now().uptimeNanoseconds)
        }
        if controlledRoot != nil { return }
        #endif
    }

    // Reading the selection belongs to the tab views. Keep the shared
    // reference here so opening the store can hand off the same selection.
    private var tabBinding: Binding<Int> {
        @Bindable var selection = tabSelection
        return $selection.value
    }

    var body: some Scene {
        #if DEBUG
        let cost = Task144RootObservation.beginCachedCatalogBodyObservation("app-scene-body-inclusive")
        defer { Task144RootObservation.finishCachedCatalogSynchronousCost("app-scene-body-inclusive", startedAt: cost) }
        #endif
        return WindowGroup {
            SyncStoreBootstrapGate(bootstrap: storeBootstrap, opened: { controller in
                openedRoot(controller)
            }, pending: {
                SyncStoreOpeningShell(bootstrap: storeBootstrap, preparation: workbookPreparation,
                    session: excelSession, selectedTab: tabBinding)
            })
            .background(LocalAuthorizationRevisionObservation(state: localAuthorizationRevisionState))
            .modifier(LocalWorkbookImportHost(preparation: workbookPreparation, session: excelSession,
                activityCenter: foregroundActivityCenter))
            .modifier(POSReadPresentationHost(auth: supabaseAuthViewModel, remote: supabaseTransportClient))
            .environment(\.catalogTransport, supabaseTransportClient)
            .environment(\.catalogAuthorization, shopDeviceRegistrationService)
            .environmentObject(supabaseAuthViewModel)
            .environment(\.foregroundCloudWorkflowActivityCenter, foregroundActivityCenter)
            .task { storeBootstrap.startIfNeeded() }
            .onOpenURL { url in
                if url.isFileURL {
                    tabSelection.value = 0
                    workbookPreparation.load([url], session: excelSession)
                } else { _ = supabaseAuthViewModel.handleOpenURL(url) }
            }
            .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { userActivity in
                _ = supabaseAuthViewModel.handleUniversalLink(userActivity)
            }
            .onChange(of: supabaseAuthViewModel.localMutationOwnerUserID) { _, _ in
                workbookPreparation.contextDidChange(session: excelSession)
            }
            .onChange(of: localAuthorizationRevisionState.revision) { _, _ in
                workbookPreparation.contextDidChange(session: excelSession)
            }
            #if DEBUG
            .task144ControlledRootControls()
            .background(Task145PerformanceWindowObservation().allowsHitTesting(false))
            .task { Task144LocalAvailabilityRootFixture.current?.prepareIfNeeded() }
            #endif
        }
    }

    private func openedRoot(_ controller: SyncStoreGenerationController) -> some View {
        openedRootContent(controller)
            .environmentObject(controller)
            .modelContainer(controller.modelContainer)
    }

    // Only the selected root enters the view graph. Keep the inactive harness
    // and failure alternatives out of the application's root type descriptor.
    private func openedRootContent(_ controller: SyncStoreGenerationController) -> AnyView {
        #if DEBUG
        if let controlledRoot = Task144LocalAvailabilityRootFixture.current {
            if ProcessInfo.processInfo.environment["TASK146_B2_DOMAIN_UI"] == "cache",
               controlledRoot.isPreparedForRoot {
                // Cache App.init already admitted this persisted fixture.
                // Ordinary root has no fixture-wide facts observer.
                return standardRootView(controller)
            }
            return AnyView(Task144ControlledRootAdmission(fixture: controlledRoot) { standardRootView(controller) })
        }
        if let task138VisualState = Self.task138ProductImageVisualState {
            return AnyView(Task138ProductImageVisualHarness(state: task138VisualState))
        }
        if Self.task139AtomicCrashHarnessRequested || Self.task139PreboundHarnessRequested {
            return AnyView(HostedXCTestRootView())
        }
        #endif
        return standardRootView(controller)
    }

    private func standardRootView(_ controller: SyncStoreGenerationController) -> AnyView {
        if let failureCode = controller.loadFailureCode {
            return AnyView(SyncStoreGenerationFailureView(failure: SafeLocalCatalogFailure(code: failureCode))
                .environmentObject(supabaseAuthViewModel))
        }
        if let task126SmokeKind = Self.task126UISmokeKind {
            return AnyView(Task126ReviewInteractionSmokeView(kind: task126SmokeKind))
        }
        #if DEBUG
        if Self.task143StorefrontUITestRequested {
            return AnyView(Task143StorefrontUITestHarness()
                .environmentObject(supabaseAuthViewModel)
                .environmentObject(productImageStore)
                .environmentObject(storefrontAuthoringStore))
        }
        #endif
        if Self.isRunningHostedXCTest {
            return AnyView(HostedXCTestRootView())
        }
        return AnyView(ContentView(
            supabaseTransportClient: supabaseTransportClient,
            supabasePullPreviewService: supabasePullPreviewService,
            syncEventOutboxDrainRecorder: syncEventOutboxDrainRecorder,
            syncEventSignalWatcher: syncEventSignalWatcher,
            shopDeviceRegistrationService: shopDeviceRegistrationService,
            shopContextOverride: controlledShopContext,
            syncStateOverride: controlledSyncState,
            catalogConflictResolutionServiceOverride: controlledConflictResolutionService,
            excelSessionOverride: excelSession, foregroundActivityCenterOverride: foregroundActivityCenter,
            selectedTabOverride: tabBinding, storeGenerationController: controller,
            workbookPreparationOverride: workbookPreparation
        )
        .environment(\.localRootPresentationState, localRootPresentationState)
        .environment(\.localModelGenerationIsCurrent, controller.rootGenerationFence)
        .environmentObject(supabaseAuthViewModel)
        .environmentObject(productImageStore)
        .environmentObject(storefrontAuthoringStore))
    }

    private var controlledShopContext: ShopContextStore? {
        #if DEBUG
        Task144LocalAvailabilityRootFixture.current?.shopContextStore
        #else
        nil
        #endif
    }
    private var controlledConflictResolutionService: CatalogConflictResolutionService? {
        #if DEBUG
        Task144LocalAvailabilityRootFixture.current?.catalogConflictResolutionService
        #else
        nil
        #endif
    }

    private var controlledSyncState: SyncStateStore? {
        #if DEBUG
        Task144LocalAvailabilityRootFixture.current?.stateStore
        #else
        nil
        #endif
    }

    private static var isRunningHostedXCTest: Bool {
        #if DEBUG
        let environment = ProcessInfo.processInfo.environment
        // B6 observes the ordinary root; admission stays in the gated test.
        if environment["TEST_RUNNER_TASK145_B6_OBSERVE"] == "1",
           environment["TEST_RUNNER_TASK145_B6_BINDING_PATH"]?.isEmpty == false,
           environment["TEST_RUNNER_TASK145_B6_MANIFEST_PATH"]?.isEmpty == false {
            return false
        }
        #endif
        return ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            && ProcessInfo.processInfo.environment["TASK115_REAL_ROOT_LIFECYCLE_TEST"] != "1"
    }

    private static var task126UISmokeKind: String? {
        #if DEBUG
        let value = ProcessInfo.processInfo.environment["TASK126_UI_SMOKE_KIND"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return value?.isEmpty == false ? value : nil
        #else
        return nil
        #endif
    }

    private static var task143StorefrontUITestRequested: Bool {
        #if DEBUG
        ProcessInfo.processInfo.environment["TASK143_STOREFRONT_UI_TEST"] == "1"
        #else
        false
        #endif
    }

    #if DEBUG
    /// Lazy so the harness runs before any normal generation controller,
    /// Supabase dependency or background task can touch app state.
    private static let task139AtomicCrashHarnessRequested =
        Task139AtomicGenerationCrashHarness.runIfRequested()

    private static let task139PreboundHarnessRequested =
        Task139PreboundResourceRuntimeHarness.runIfRequested()

    private static var task138ProductImageVisualState: Task138ProductImageVisualState? {
        Task138ProductImageVisualState(
            environmentValue: ProcessInfo.processInfo.environment["TASK138_PRODUCT_IMAGE_VISUAL_STATE"]
        )
    }

    private static var task140UITestRequested: Bool {
        ProcessInfo.processInfo.environment["TASK140_UI_TEST"] == "1"
    }

    private static var task141ResetUIStateRequested: Bool {
        ProcessInfo.processInfo.environment["TASK141_RESET_UI_STATE"] == "1"
    }

    private static func resetTask141UIState() {
        guard let bundleIdentifier = Bundle.main.bundleIdentifier else { return }
        UserDefaults.standard.removePersistentDomain(forName: bundleIdentifier)
    }
    #endif

    private static func makeHostedXCTestDependencies() -> SupabaseAppDependencies {
        SupabaseAppDependencies(
            authViewModel: SupabaseAuthViewModel(authService: nil, initialError: .configMissing),
            supabaseTransportClient: nil,
            pullPreviewService: nil,
            syncEventOutboxDrainRecorder: nil,
            syncEventSignalWatcher: nil,
            shopDeviceRegistrationService: nil,
            productImageStore: ProductImageStore(service: nil),
            storefrontAuthoringStore: StorefrontAuthoringStore(service: nil)
        )
    }

    private static func makeSupabaseDependencies() -> SupabaseAppDependencies {
        do {
            let config = try SupabaseConfig.load()
            let provider = SupabaseClientProvider(config: config)
            let weChatConfiguration = WeChatAuthConfiguration.load()
            let weChatGateway: any WeChatAuthGateway = weChatConfiguration.gatewayBaseURL.map {
                HTTPWeChatAuthGateway(baseURL: $0)
            } ?? UnconfiguredWeChatAuthGateway()
            let weChatDeviceIDStore = WeChatDeviceIDStore()
            #if os(iOS)
            let weChatCodeProvider: any WeChatAuthorizationCodeProviding =
                OpenSDKWeChatAuthorizationCodeProvider(configuration: weChatConfiguration)
            #else
            let weChatCodeProvider: any WeChatAuthorizationCodeProviding =
                UnconfiguredWeChatAuthorizationCodeProvider()
            #endif
            let weChatCoordinator = WeChatAuthCoordinator(
                configuration: weChatConfiguration,
                codeProvider: weChatCodeProvider,
                deviceID: { weChatDeviceIDStore.getOrCreate() },
                gateway: weChatGateway
            )
            let authService = SupabaseAuthService(
                provider: provider,
                weChatCoordinator: weChatCoordinator
            )
            let shopDeviceRegistrationService = ShopDeviceRegistrationService(clientProvider: provider)
            let supabaseTransportClient = SupabaseTransportClient(clientProvider: provider)
            let previewService = SupabasePullPreviewService(
                inventoryService: RecoveryRemoteSupabaseAdapter(remote: supabaseTransportClient),
                pageSize: 1_000,
                catalogRowBudget: nil,
                productPricePreviewSampleLimit: 1_000
            )
            let syncEventOutboxDrainRecorder: (any SyncEventRecording)? = SupabaseSyncEventLiveRecorder(
                configProvider: SupabaseSyncEventLiveRecorderConfigurationProvider(),
                sessionProvider: authService,
                transport: SupabaseSyncEventRPCTransport(clientProvider: provider)
            )
            let syncEventSignalWatcher = SupabaseSyncEventSignalWatcher(clientProvider: provider)
            let productImageScopeAuthorization: ProductImageScopeAuthorizationProvider = { scope in
                guard provider.client.auth.currentSession?.user.id == scope.accountID else {
                    return false
                }
                let bindingStore = AccountBindingStore()
                let accountHash = AccountBindingStore.accountHash(for: scope.accountID)
                let selectedShop = SelectedShopStore().selectedShop(accountHash: accountHash)
                return ProductImageOwnerStoreGate.allows(
                    scope: scope,
                    selectedShop: selectedShop,
                    binding: bindingStore.currentBinding,
                    hasPendingReplacement: bindingStore.hasPendingReplacementJournal
                )
            }
            let productImageStore = ProductImageStore(
                service: config.productImageAPIBaseURL.map { apiBaseURL in
                    ProductImageService(
                        apiBaseURL: apiBaseURL,
                        storageBaseURL: config.projectURL,
                        scopeAuthorizationProvider: productImageScopeAuthorization
                    ) {
                        guard let session = provider.client.auth.currentSession,
                              !session.isExpired else {
                            return nil
                        }
                        return ProductImageSessionSnapshot(
                            accountID: session.user.id,
                            accessToken: session.accessToken
                        )
                    }
                },
                scopeAuthorizationProvider: productImageScopeAuthorization
            )
            let storefrontAuthoringStore = StorefrontAuthoringStore(
                service: SupabaseStorefrontAuthoringService(transport: supabaseTransportClient)
            )
            return SupabaseAppDependencies(
                authViewModel: SupabaseAuthViewModel(
                    authService: authService,
                    shopDeviceRegistrationService: shopDeviceRegistrationService
                ),
                supabaseTransportClient: supabaseTransportClient,
                pullPreviewService: previewService,
                syncEventOutboxDrainRecorder: syncEventOutboxDrainRecorder,
                syncEventSignalWatcher: syncEventSignalWatcher,
                shopDeviceRegistrationService: shopDeviceRegistrationService,
                productImageStore: productImageStore,
                storefrontAuthoringStore: storefrontAuthoringStore
            )
        } catch SupabaseConfigError.configMissing {
            return SupabaseAppDependencies(
                authViewModel: SupabaseAuthViewModel(authService: nil, initialError: .configMissing),
                supabaseTransportClient: nil,
                pullPreviewService: nil,
                syncEventOutboxDrainRecorder: nil,
                syncEventSignalWatcher: nil,
                shopDeviceRegistrationService: nil,
                productImageStore: ProductImageStore(service: nil),
                storefrontAuthoringStore: StorefrontAuthoringStore(service: nil)
            )
        } catch SupabaseConfigError.invalidConfig {
            return SupabaseAppDependencies(
                authViewModel: SupabaseAuthViewModel(authService: nil, initialError: .invalidConfig),
                supabaseTransportClient: nil,
                pullPreviewService: nil,
                syncEventOutboxDrainRecorder: nil,
                syncEventSignalWatcher: nil,
                shopDeviceRegistrationService: nil,
                productImageStore: ProductImageStore(service: nil),
                storefrontAuthoringStore: StorefrontAuthoringStore(service: nil)
            )
        } catch {
            return SupabaseAppDependencies(
                authViewModel: SupabaseAuthViewModel(authService: nil, initialError: .unknown(message: String(describing: error))),
                supabaseTransportClient: nil,
                pullPreviewService: nil,
                syncEventOutboxDrainRecorder: nil,
                syncEventSignalWatcher: nil,
                shopDeviceRegistrationService: nil,
                productImageStore: ProductImageStore(service: nil),
                storefrontAuthoringStore: StorefrontAuthoringStore(service: nil)
            )
        }
    }
}

private struct SyncStoreGenerationFailureView: View {
    let failure: SafeLocalCatalogFailure
    @AppStorage("appTheme") private var appTheme = "system"
    @AppStorage("appLanguage") private var appLanguage = "system"
    @State private var selectedTab = 0

    var body: some View {
        TabView(selection: $selectedTab) {
            ForEach(0..<3) { index in
                NavigationStack {
                    ContentUnavailableView {
                        Label(L("sync.local.unavailable.title"), systemImage: "externaldrive.badge.exclamationmark")
                    } description: {
                        Text(L("sync.local.unavailable.detail"))
                    } actions: {
                        Button(L("common.details")) { selectedTab = 3 }
                    }
                    .navigationTitle(L(["tab.inventory", "tab.database", "tab.history"][index]))
                    .accessibilityIdentifier("sync-store-generation-fail-closed")
                }
                .tabItem {
                    Label(L(["tab.inventory", "tab.database", "tab.history"][index]),
                          systemImage: ["doc.on.doc", "shippingbox", "clock.arrow.circlepath"][index])
                }.tag(index)
            }
            NavigationStack { SafeOptionsView(failure: failure) }
                .tabItem { Label(L("tab.options"), systemImage: "gearshape") }.tag(3)
        }
        .localeOverride(for: appLanguage)
        .preferredColorScheme(appTheme == "light" ? .light : appTheme == "dark" ? .dark : nil)
    }
}

private struct HostedXCTestRootView: View {
    var body: some View {
        Color.clear
            .accessibilityHidden(true)
    }
}

#if DEBUG
private struct Task143StorefrontUITestHarness: View {
    @StateObject private var shopContext = ShopContextStore()
    @StateObject private var storefrontStore: StorefrontAuthoringStore
    @State private var filter = StorefrontListFilter.all
    private let scope: StorefrontScope
    private let product: Product

    init() {
        let accountID = UUID(uuidString: "14300000-0000-4000-8000-000000000001")!
        let shopID = UUID(uuidString: "14300000-0000-4000-8000-000000000002")!
        let productID = UUID(uuidString: "14300000-0000-4000-8000-000000000003")!
        scope = StorefrontScope(accountID: accountID, shopID: shopID)
        product = Product(
            barcode: "TASK143-UI",
            remoteID: productID,
            productName: "Prodotto interno sintetico",
            retailPrice: 1_000
        )
        _storefrontStore = StateObject(
            wrappedValue: StorefrontAuthoringStore(
                service: Task143StorefrontUITestService(productID: productID),
                defaults: UserDefaults(suiteName: "Task143UI.\(UUID())")!,
                pendingStorage: StorefrontPendingFileStorage(directory:
                    FileManager.default.temporaryDirectory.appendingPathComponent("Task143UI.\(UUID())"))
            )
        )
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                StorefrontFilterBar(selection: $filter)
                    .padding(.vertical, 8)
                Text(storefrontStore.isFilterLoading ? "loading" : "\(filter.rawValue):\(storefrontStore.filteredProductIDs.count)")
                    .accessibilityIdentifier("storefront.filter.result")
                Form {
                    StorefrontEditorSection(
                        product: product,
                        operationalName: "Synthetic product",
                        operationalRetailPrice: 1_000,
                        operationalCategoryRemoteID: nil
                    )
                }
            }
            .navigationTitle("Storefront UI Test")
        }
        .task { storefrontStore.activate(scope: scope) }
        .onChange(of: filter) { _, value in
            storefrontStore.resetFilter(value, query: nil, scope: scope)
        }
        .environmentObject(shopContext)
        .environmentObject(storefrontStore)
        .environment(\.task143StorefrontScopeOverride, scope)
        .environment(\.task143StorefrontCanMutateOverride, true)
    }
}

@MainActor
private final class Task143StorefrontUITestService: StorefrontAuthoringServicing {
    let productID: UUID
    private var suspendedMutation: CheckedContinuation<StorefrontAuthoringMutationResponse, any Error>?
    private var suspendedPublished: CheckedContinuation<StorefrontAuthoringSummaryResponse, any Error>?

    init(productID: UUID) {
        self.productID = productID
    }

    func read(
        scope: StorefrontScope,
        productIDs: [UUID]
    ) async throws -> StorefrontAuthoringReadResponse {
        let publication = try fixture(version: 7, name: "Nome pubblico sintetico")
        return StorefrontAuthoringReadResponse(
            ok: true,
            code: "ok",
            shopId: scope.shopID,
            rows: productIDs.contains(productID) ? [publication] : [],
            categories: [
                StorefrontCategory(
                    categoryId: UUID(uuidString: "14300000-0000-4000-8000-000000000004")!,
                    sourceCategoryId: nil,
                    publicName: "Categoria sintetica",
                    status: "active",
                    updatedAt: "2026-08-21T12:00:00Z"
                )
            ],
            pagination: StorefrontPagination(total: 1)
        )
    }

    func readSummary(
        scope: StorefrontScope,
        filter: StorefrontListFilter,
        query: String?,
        productIDs: [UUID]?,
        page: Int
    ) async throws -> StorefrontAuthoringSummaryResponse {
        suspendedMutation?.resume(throwing: StorefrontAuthoringError.conflict(try fixture(version: 8, name: "Changed by Admin")))
        suspendedMutation = nil
        if filter == .published {
            return try await withCheckedThrowingContinuation { suspendedPublished = $0 }
        }
        suspendedPublished?.resume(throwing: StorefrontAuthoringError.offline)
        suspendedPublished = nil
        let row = StorefrontPublicationSummary(
            sourceProductId: productID, status: "draft", publicName: "Synthetic draft",
            publicPrice: 1_000, storefrontCategoryId: nil, publicImageId: nil,
            version: 7, updatedAt: nil, differsFromOperational: false
        )
        return StorefrontAuthoringSummaryResponse(
            ok: true, code: "ok", shopId: scope.shopID, rows: [row],
            pagination: StorefrontPagination(page: page, total: 1)
        )
    }

    func mutate(
        scope: StorefrontScope,
        productID: UUID,
        operation: StorefrontMutationOperation,
        draft: StorefrontEditorDraft,
        expectedVersion: Int64,
        idempotencyKey: UUID
    ) async throws -> StorefrontAuthoringMutationResponse {
        if ProcessInfo.processInfo.environment["TASK144_MUTATION_UI_TEST"] == "1" {
            return try await withCheckedThrowingContinuation { suspendedMutation = $0 }
        }
        throw StorefrontAuthoringError.conflict(
            try fixture(version: 8, name: "Aggiornato da Admin")
        )
    }

    private func fixture(version: Int64, name: String) throws -> StorefrontPublication {
        let json: [String: Any] = [
            "publicationId": "14300000-0000-4000-8000-000000000005",
            "sourceProductId": productID.uuidString.lowercased(),
            "status": "draft",
            "publicName": name,
            "publicDescription": "Descrizione pubblica sintetica",
            "storefrontCategoryId": "14300000-0000-4000-8000-000000000004",
            "publicPrice": 1_000,
            "priceSourceMode": "override",
            "featured": false,
            "homeOrder": 0,
            "pickupEnabled": true,
            "deliveryEnabled": false,
            "reservationEnabled": false,
            "availability": "available",
            "version": version,
            "updatedAt": "2026-08-21T12:00:00Z",
            "mutationSource": "admin",
            "changedFields": ["publicName"]
        ]
        return try JSONDecoder().decode(
            StorefrontPublication.self,
            from: JSONSerialization.data(withJSONObject: json)
        )
    }
}
#endif

private struct SupabaseAppDependencies {
    let authViewModel: SupabaseAuthViewModel
    let supabaseTransportClient: SupabaseTransportClient?
    let pullPreviewService: SupabasePullPreviewService?
    let syncEventOutboxDrainRecorder: (any SyncEventRecording)?
    let syncEventSignalWatcher: SupabaseSyncEventSignalWatcher?
    let shopDeviceRegistrationService: ShopDeviceRegistrationService?
    let productImageStore: ProductImageStore
    let storefrontAuthoringStore: StorefrontAuthoringStore
}

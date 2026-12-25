import Foundation

/// Foreground signal source for the sanitized shop-scoped event RPC.
///
/// `public.sync_events` can contain historical raw metadata and therefore no
/// longer grants client SELECT. A Postgres Changes subscription would either
/// fail after that security boundary or reintroduce the leakage. This bounded
/// timer probes only the head of the authorized, filtered event page.
/// `shop_sync_event_page_v1` enforces RLS, shop/device authorization and metadata
/// redaction server-side. All event application stays with the orchestrator.
@MainActor
final class SupabaseSyncEventSignalWatcher {
    private static let pollNanoseconds: UInt64 = 2_000_000_000

    private var ownerUserID: UUID?
    private var selectedShopID: UUID?
    private var pollingTask: Task<Void, Never>?

    private let events: ShopScopedIncrementalRPCClient
    private var settled: Task126VerifiedOwnerStoreScope?
    private var prior: ScopedEventSignal?
    private var probe: Task<Void, Never>?

    init(clientProvider: SupabaseClientProvider) {
        events = ShopScopedIncrementalRPCClient(remote: SupabaseTransportClient(clientProvider: clientProvider))
    }

    func invalidateQuietPeriod() {
        settled = nil
        probe?.cancel()
        probe = nil
    }

    func completedCleanPass(_ scope: Task126VerifiedOwnerStoreScope) {
        guard ownerUserID == scope.ownerUserID, selectedShopID == scope.shopID else { return }
        settled = scope
    }

    private func tick(onSignal: @escaping @MainActor @Sendable () -> Void) {
        // A slow probe never delays a normal poll past the next tick.
        guard probe == nil, let scope = settled,
              let current = try? Task126OwnerStoreGate.captureAutomaticScope(ownerUserID: scope.ownerUserID),
              scope == current else {
            invalidateQuietPeriod()
            onSignal()
            return
        }
        probe = Task { @MainActor [weak self, events] in
            let observed = try? await events.signalIfQuiet(scope)
            guard !Task.isCancelled, let self, self.settled == scope else { return }
            self.probe = nil
            let unchanged = observed != nil && observed == self.prior
            self.prior = observed
            if !unchanged {
                self.invalidateQuietPeriod()
                onSignal()
            }
        }
    }

    func start(
        ownerUserID: UUID,
        selectedShopID: UUID,
        onSignal: @escaping @MainActor @Sendable () -> Void
    ) {
        guard self.ownerUserID != ownerUserID || self.selectedShopID != selectedShopID else { return }
        stop()
        self.ownerUserID = ownerUserID
        self.selectedShopID = selectedShopID
        pollingTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: Self.pollNanoseconds)
                } catch {
                    return
                }
                guard !Task.isCancelled,
                      self?.ownerUserID == ownerUserID,
                      self?.selectedShopID == selectedShopID else {
                    return
                }
                self?.tick(onSignal: onSignal)
            }
        }
    }

    func stop() {
        invalidateQuietPeriod()
        prior = nil
        ownerUserID = nil
        selectedShopID = nil
        pollingTask?.cancel()
        pollingTask = nil
    }
}

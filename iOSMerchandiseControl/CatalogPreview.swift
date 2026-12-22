import Combine
import SwiftUI

private struct CatalogAuthorizationKey: EnvironmentKey {
    static let defaultValue: ShopDeviceRegistrationService? = nil
}

private struct CatalogTransportKey: EnvironmentKey {
    static let defaultValue: SupabaseTransportClient? = nil
}

extension EnvironmentValues {
    var catalogAuthorization: ShopDeviceRegistrationService? {
        get { self[CatalogAuthorizationKey.self] }
        set { self[CatalogAuthorizationKey.self] = newValue }
    }
    var catalogTransport: SupabaseTransportClient? {
        get { self[CatalogTransportKey.self] }
        set { self[CatalogTransportKey.self] = newValue }
    }
}

/// A preview is scoped to one installation and has no access to the local writer or sync watermark.
nonisolated enum CatalogPreview {
    struct Scope: Equatable, Sendable {
        let owner: UUID
        let shop: UUID
        let device: String
        let generation: UUID
        let stamp: String?
        let revision: Int

        @MainActor static func current(auth: SupabaseAuthViewModel, provider: SupabaseClientProvider,
                                       verified: String?) -> Scope? {
            guard auth.isSignedIn, !auth.isTransitioning, let owner = auth.sessionInfo?.userID,
                  let verified, DeviceInstallIDStore().lastKnownDeviceInstallID == verified else { return nil }
            let generation = provider.authSnapshot.generation
            let account = AccountBindingStore.accountHash(for: owner)
            let store = SelectedShopStore()
            let stamp = store.readSelectionStamp(accountHash: account)
            guard provider.acceptsAuthGeneration(generation),
                  !provider.requiresReauthentication(generation: generation),
                  let shop = store.selectedShop(accountHash: account), shop.selectable, shop.status == "active",
                  ["shop_owner", "shop_manager"].contains(shop.role),
                  !store.hasConfirmedDeviceDenial(accountHash: account, shopID: shop.shopID,
                      deviceIdentityHash: DeviceInstallIDStore.identityHash(for: verified)),
                  store.readSelectionStamp(accountHash: account) == stamp else { return nil }
            return Scope(owner: owner, shop: shop.shopID, device: verified, generation: generation,
                         stamp: stamp, revision: store.localAuthorizationRevision)
        }
    }

    struct Cursor: Codable, Equatable, Sendable {
        let barcode: String
        let id: UUID
        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.id == rhs.id && lhs.barcode.utf8.elementsEqual(rhs.barcode.utf8)
        }
        func precedes(_ rhs: Self) -> Bool {
            barcode.utf8.elementsEqual(rhs.barcode.utf8) ? id.uuidString < rhs.id.uuidString
                : barcode.utf8.lexicographicallyPrecedes(rhs.barcode.utf8)
        }
    }

    struct Query: Encodable, Sendable {
        let p_shop_id: UUID
        let p_device_identifier: String
        let p_query: String?
        let p_barcode: String?
        let p_after_barcode: String?
        let p_after_id: UUID?

        init(scope: Scope, text: String, exact: String?, after: Cursor?) throws {
            let term = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard exact != nil || term.utf8.count <= 1024, exact == nil || after == nil,
                  exact?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != true else { throw Issue.invalid }
            p_shop_id = scope.shop
            p_device_identifier = scope.device
            p_query = exact == nil && !term.isEmpty ? term : nil
            p_barcode = exact
            p_after_barcode = after?.barcode
            p_after_id = after?.id
        }
    }

    struct Row: Decodable, Identifiable, Sendable {
        let id: UUID
        let barcode: String
        let item_number: String?
        let product_name: String?
        let second_product_name: String?
        let supplier_name: String?
        let category_name: String?
        let purchase_price: Decimal?
        let retail_price: Decimal?
        let stock_quantity: Decimal?
        let updated_at: String
        var key: Cursor { .init(barcode: barcode, id: id) }
    }

    struct Page: Decodable, Sendable {
        let contract_version: Int
        let principal_id: UUID
        let shop_id: UUID
        let rows: [Row]
        let next: Cursor?
    }

    enum Issue: Error { case invalid, denied, expired, unavailable }

    static func decode(_ data: Data, scope: Scope, query: Query) throws -> Page {
        let page = try JSONDecoder().decode(Page.self, from: data)
        guard page.contract_version == 1, page.principal_id == scope.owner, page.shop_id == scope.shop,
              page.rows.count <= (query.p_barcode == nil ? 20 : 1),
              Set(page.rows.map(\.id)).count == page.rows.count,
              page.next == nil || (page.rows.count == 20 && page.next == page.rows.last?.key) else {
            throw Issue.invalid
        }
        var previous: Cursor?
        if let barcode = query.p_after_barcode, let id = query.p_after_id { previous = Cursor(barcode: barcode, id: id) }
        for row in page.rows {
            if let exact = query.p_barcode, !exact.utf8.elementsEqual(row.barcode.utf8) { throw Issue.invalid }
            if let previous, !previous.precedes(row.key) { throw Issue.invalid }
            previous = row.key
        }
        return page
    }

    static func read(scope: Scope, query: Query,
                     current: @MainActor @Sendable () -> Bool,
                     send: @Sendable () async throws -> Data) async throws -> Page {
        for attempt in 0...2 {
            try Task.checkCancellation()
            guard await current() else { throw CancellationError() }
            do {
                let data = try await send()
                try Task.checkCancellation()
                let result = try decode(data, scope: scope, query: query)
                guard await current() else { throw CancellationError() }
                return result
            } catch {
                let failure = AutomaticSyncFailure.classify(error)
                if failure.category == .authorization { throw Issue.denied }
                if failure.category == .authentication { throw Issue.expired }
                try Task.checkCancellation()
                guard await current() else { throw CancellationError() }
                guard failure.disposition == .transient, attempt < 2 else { throw error }
                let wait = max(attempt == 0 ? 0.4 : 1.2, failure.retryAfterUntil?.timeIntervalSinceNow ?? 0)
                guard wait <= 10 else { throw Issue.unavailable }
                try await Task.sleep(for: .seconds(wait))
            }
        }
        throw Issue.unavailable
    }
}

/// The same read-only surface is used for an incomplete first copy and a scanner miss.
struct CatalogPreviewView: View {
    @Environment(\.catalogTransport) private var remote
    @Environment(\.catalogAuthorization) private var authorization
    @EnvironmentObject private var auth: SupabaseAuthViewModel
    @EnvironmentObject private var shops: ShopContextStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var provider: SupabaseClientProvider?
    @State private var installation: String?
    @State private var admitted: CatalogPreview.Scope?
    @State private var page: CatalogPreview.Page?
    @State private var received: Date?
    @State private var input = ""
    @State private var exact: String?
    @State private var cursors: [CatalogPreview.Cursor] = []
    @State private var request = UUID()
    private struct Camera: Identifiable {
        let id = UUID()
        let scope: CatalogPreview.Scope
    }
    @State private var scanner: Camera?
    @State private var destination: [CatalogPreview.Cursor]?
    @State private var visible = Set<UUID>()
    @State private var confirming = false
    @State private var selected: CatalogPreview.Row?
    @State private var busy = true
    @State private var status: String?
    @State private var notice = 0
    @State private var scanInvalidated = false

    var scan: CatalogLocalReader.Notice? = nil
    var valid: () -> Bool = { true }
    var create: (() -> Void)? = nil
    var transfer: ((LocalRootPresentationState.CatalogPosition?) -> Void)? = nil

    private func rememberPosition(_ anchor: Data?) {
        guard let transfer, let provider, let scope = admitted, scope == current else { return }
        transfer(.init(owner: scope.owner, shop: scope.shop,
                       deviceHash: DeviceInstallIDStore.identityHash(for: scope.device),
                       filter: input, anchor: anchor, exact: exact.map { Data($0.utf8) },
                       stillCurrent: { [weak auth, weak provider] in
            guard let auth, let provider else { return false }
            return CatalogPreview.Scope.current(auth: auth, provider: provider, verified: scope.device) == scope
        }))
    }

    private var current: CatalogPreview.Scope? {
        guard let provider else { return nil }
        return .current(auth: auth, provider: provider, verified: installation)
    }

    private struct Key: Equatable {
        let scope: CatalogPreview.Scope?
        let request: UUID
        let active: Bool
    }

    private var key: Key { Key(scope: admitted, request: request, active: phase == .active) }

    var body: some View {
        VStack(spacing: 10) {
            if let scan {
                HStack {
                    if valid() { Text(scan.code).font(.headline) }
                    Spacer()
                    Button(L("common.close")) { dismiss() }
                }
            } else {
                Text(L("database.first_snapshot.preparing"))
                    .accessibilityIdentifier("task144.database.first-snapshot-preparing")
                HStack {
                    TextField(L("database.search_placeholder"), text: Binding(get: { input }, set: {
                        input = $0
                        exact = nil
                        change(reset: true)
                    })).textFieldStyle(.roundedBorder)
                    if !input.isEmpty {
                        Button(L("database.search.clear"), systemImage: "xmark.circle") {
                            input = ""
                            exact = nil
                            change(reset: true)
                        }.labelStyle(.iconOnly)
                    }
                    Button(L("database.action.scan"), systemImage: "camera.viewfinder") {
                        if let admitted, current == admitted { scanner = Camera(scope: admitted) }
                    }.labelStyle(.iconOnly)
                }
            }
            Text(L("catalog.partial")).font(.footnote).foregroundStyle(.secondary)
            if busy && notice > 0 {
                ProgressView()
                if notice == 2 { Text(L("catalog.verifying")) }
            }
            if let status {
                Text(L(status))
                Button(L("options.supabase.automaticSync.action.retry")) {
                    guard !busy else { return }
                    refresh()
                    change(reset: false)
                }.disabled(busy)
            }
            if let admitted, current == admitted, valid(), let page {
                if let received {
                    Text(received, style: .time).font(.caption)
                        .accessibilityLabel(L("catalog.updated") + " " + received.formatted(date: .omitted, time: .shortened))
                }
                if scan == nil && (!cursors.isEmpty || page.next != nil) {
                    HStack {
                        if !cursors.isEmpty {
                            Button(L("common.previous")) {
                                destination = Array(cursors.dropLast())
                                change(reset: false)
                            }
                        }
                        Spacer()
                        if let next = page.next {
                            Button(L("common.next")) {
                                destination = cursors + [next]
                                change(reset: false)
                            }
                        }
                    }.disabled(busy)
                }
                if page.rows.isEmpty {
                    Text(L("catalog.no_match"))
                    if create != nil, !busy, status == nil {
                        Button(L("catalog.scan.create")) {
                            guard valid(), current == admitted else { return }
                            confirming = true
                            change(reset: true)
                        }
                    }
                } else if scan != nil, let row = page.rows.first {
                    details(row)
                } else {
                    List(page.rows) { row in
                        Button {
                            guard !busy, current == admitted, valid() else { return }
                            selected = row
                            rememberPosition(Data(row.barcode.utf8))
                        } label: {
                            VStack(alignment: .leading) {
                                Text(row.product_name ?? row.barcode).font(.headline)
                                Text(row.barcode).font(.caption)
                            }
                        }
                        .onAppear { visible.insert(row.id) }
                        .onDisappear { visible.remove(row.id) }
                    }.id(cursors.count)
                    .onChange(of: visible) { _, ids in
                        guard current == admitted, valid(), !busy, selected == nil,
                              let head = page.rows.first(where: { ids.contains($0.id) }) else { return }
                        rememberPosition(Data(head.barcode.utf8))
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding()
        .task {
            guard let remote else { busy = false; status = "catalog.unavailable"; return }
            provider = await remote.manualRequestProvider()
            await prepare()
            guard let provider else { return }
            for await _ in provider.authClientChanges() {
                if Task.isCancelled { return }
                refresh()
            }
        }
        .task(id: key) { await read(key) }
        .onChange(of: scan != nil && !valid(), initial: true) { _, invalidScan in
            if invalidScan { dismiss() }
        }
        .onChange(of: auth.state) { _, _ in refresh() }
        .onChange(of: auth.sessionInfo) { _, _ in refresh() }
        .onChange(of: shops.context) { _, _ in refresh() }
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: RunLoop.main)) { _ in refresh() }
        .sheet(item: $scanner) { camera in
            ScannerView(title: L("database.scanner_title"),
                        fallbackActionTitle: L("scanner.action.enter_manually"),
                        onFallbackRequested: {
                            if scanner?.id == camera.id { scanner = nil }
                        }) { code in
                guard scanner?.id == camera.id, current == camera.scope, valid() else { return }
                scanner = nil
                exact = code
                input = code
                change(reset: true)
            }
        }
        .sheet(item: $selected) { row in
            if let admitted, current == admitted, valid() {
                VStack { details(row); Button(L("common.close")) { selected = nil } }.padding()
            }
        }
    }

    private func details(_ row: CatalogPreview.Row) -> some View {
        List {
            Text(row.barcode)
            if let item = row.item_number { Text(item) }
            if let name = row.product_name { Text(name) }
            if let other = row.second_product_name { Text(other) }
            if let supplier = row.supplier_name { Text(supplier) }
            if let category = row.category_name { Text(category) }
            if let value = row.purchase_price { LabeledContent(L("product.field.purchase_price"), value: value.formatted()) }
            if let value = row.retail_price { LabeledContent(L("product.field.retail_price"), value: value.formatted()) }
            if let value = row.stock_quantity { LabeledContent(L("product.field.stock_quantity"), value: value.formatted()) }
        }
    }

    private func prepare() async {
        let device = await Task.detached(priority: .userInitiated) {
            try? DeviceInstallIDStore().requireDeviceInstallID()
        }.value
        if Task.isCancelled { return }
        installation = device
        refresh()
        if admitted == nil { busy = false; status = "catalog.unavailable" }
    }

    private func refresh() {
        guard !scanInvalidated else { return }
        let scope = current
        guard admitted != scope else { return }
        if admitted != nil {
            confirming = false
            input = ""
            exact = nil
            scanner = nil
            transfer?(nil)
            selected = nil
            if scan != nil {
                // Il codice appartiene alla sessione di scansione originaria.
                scanInvalidated = true
                admitted = nil
                page = nil
                request = UUID()
                busy = false
                dismiss()
                return
            }
        }
        admitted = scope
        change(reset: true)
        if scope == nil { busy = false; status = "catalog.denied" }
    }

    private func change(reset: Bool) {
        if reset {
            destination = nil
            cursors.removeAll()
            visible.removeAll()
            selected = nil
            page = nil
            if admitted != nil { rememberPosition(nil) }
        }
        status = nil
        notice = 0
        busy = true
        request = UUID()
    }

    private func read(_ original: Key) async {
        guard original.active, let remote, let authorization else { return }
        if original.scope == nil {
            if provider != nil && busy { await prepare() }
            return
        }
        guard let scope = original.scope, scope == current, valid(), key == original else { return }
        if page != nil && !busy { return }
        busy = true
        notice = 0
        let feedback = Task {
            try await Task.sleep(for: .seconds(1))
            if key == original { notice = 1 }
            try await Task.sleep(for: .seconds(2))
            if key == original { notice = 2 }
        }
        defer {
            feedback.cancel()
            if key == original && !Task.isCancelled { busy = false }
        }
        do {
            let target = destination ?? cursors
            let query = try CatalogPreview.Query(scope: scope, text: input, exact: scan?.code ?? exact, after: target.last)
            if query.p_query != nil && target.isEmpty { try await Task.sleep(for: .milliseconds(250)) }
            let device = await authorization.currentOwnerDeviceStatus(reason: "catalog_preview", force: false)
            guard !Task.isCancelled, key == original, current == scope, valid() else { return }
            guard device.status == "active" else {
                if device.status == "unauthorized" { throw CatalogPreview.Issue.expired }
                if ["blocked", "revoked", "retired", "suspended", "disabled"].contains(device.status) { throw CatalogPreview.Issue.denied }
                throw CatalogPreview.Issue.unavailable
            }
            let answer = try await CatalogPreview.read(scope: scope, query: query, current: {
                original == key && scope == current && valid()
            }, send: {
                try await remote.boundedRPC("mobile_catalog_page_v1", parameters: query, maximumResponseBytes: 524_288)
            })
            guard !Task.isCancelled, key == original, current == scope, valid() else { return }
            if confirming, answer.rows.isEmpty, let create {
                confirming = false
                dismiss()
                create()
                return
            }
            confirming = false
            cursors = target
            destination = nil
            visible.removeAll()
            rememberPosition(answer.rows.first.map { Data($0.barcode.utf8) })
            page = answer
            received = Date()
            status = nil
        } catch CatalogPreview.Issue.denied {
            if current == scope {
                page = nil
                confirming = false
                status = "catalog.denied"
                shops.rejectCatalogAccess(scope)
                refresh()
            }
        } catch {
            if !Task.isCancelled && key == original {
                confirming = false
                let expired = (error as? CatalogPreview.Issue) == .expired
                if expired {
                    page = nil
                    selected = nil
                    transfer?(nil)
                }
                status = expired ? "catalog.denied" : "catalog.unavailable"
            }
        }
    }
}

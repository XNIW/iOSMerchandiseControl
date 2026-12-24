import Foundation
import SwiftData

/// Identità esatta del codice, indipendente dalla normalizzazione del filtro testuale.
@MainActor
enum CatalogLocalReader {
    struct Scope: Equatable {
        let container: ObjectIdentifier
        let owner: UUID?
        let generation: UInt64
        let authorization: Int

        @MainActor init(_ context: ModelContext, owner: UUID?) {
            container = ObjectIdentifier(context.container)
            self.owner = owner
            generation = Task126OwnerStoreGate.localBodyProofAdmissionGeneration()
            authorization = UserDefaults.standard.integer(forKey: SelectedShopStore.localAuthorizationRevisionKey)
        }
    }

    struct Scan: Identifiable {
        let id = UUID()
        let scope: Scope
    }

    struct Notice: Identifiable {
        let id = UUID()
        let scan: Scan
        let code: String
        let message: String
        let canCreate: Bool
    }

    enum Result {
        case found(Product)
        case absentOffline
        case verificationRequired
        case failed
        case superseded
    }

    enum ReadError: Error { case ambiguous }

    static func exact(_ code: String, in context: ModelContext) throws -> Product? {
        var request = FetchDescriptor<Product>(predicate: #Predicate { $0.barcode == code })
        request.fetchLimit = 2
        let matches = try context.fetch(request)
        guard matches.count < 2 else { throw ReadError.ambiguous }
        guard let product = matches.first else { return nil }
        guard product.barcode.utf8.elementsEqual(code.utf8), product.remoteDeletedAt == nil else {
            // Una corrispondenza ambigua o ritirata non autorizza la creazione.
            throw ReadError.ambiguous
        }
        return product
    }

    static func lookup(_ code: String, in context: ModelContext, scan: Scan,
                       current: () -> Bool, canWrite: () -> Bool) -> Result {
        guard current() else { return .superseded }
        do {
            let item = try exact(code, in: context)
            guard current() else { return .superseded }
            if let item { return .found(item) }
            let complete = Task126OwnerStoreGate.permitsSameScopeLocalAccess(
                modelContainer: context.container, ownerUserID: scan.scope.owner)
            guard complete, canWrite(), AutomaticSyncNetworkReachabilityObserver.systemPathIsUnsatisfied == true
            else { return .verificationRequired }
            return current() ? .absentOffline : .superseded
        } catch {
            return current() ? .failed : .superseded
        }
    }
}

/// Le liste chiedono solo il conteggio. Le righe vengono lette esclusivamente
/// per la relazione da modificare, nel contesto della mutazione autorizzata.
@MainActor
enum CatalogRelation: Equatable {
    case supplier(PersistentIdentifier)
    case category(PersistentIdentifier)

    private var descriptor: FetchDescriptor<Product> {
        switch self {
        case .supplier(let id):
            return FetchDescriptor(predicate: #Predicate<Product> { $0.supplier?.persistentModelID == id })
        case .category(let id):
            return FetchDescriptor(predicate: #Predicate<Product> { $0.category?.persistentModelID == id })
        }
    }

    func count(in context: ModelContext) throws -> Int {
        try context.fetchCount(descriptor)
    }

    struct Confirmation {
        let relation: CatalogRelation
        let count: Int
        let active: Set<PersistentIdentifier>
    }

    /// Solo al gesto di eliminazione. La conferma resta legata ai prodotti
    /// interessati anche se nel frattempo cambia la selezione a parità di numero.
    func confirmation(in context: ModelContext, displayedCount: Int?) throws -> Confirmation {
        let count = try count(in: context)
        guard displayedCount == count else {
            throw Task126OwnerStoreGateError.localRemoteConflictRequiresReview
        }
        let active: FetchDescriptor<Product>
        switch self {
        case .supplier(let id):
            active = FetchDescriptor(predicate: #Predicate<Product> {
                $0.supplier?.persistentModelID == id && $0.remoteDeletedAt == nil
            })
        case .category(let id):
            active = FetchDescriptor(predicate: #Predicate<Product> {
                $0.category?.persistentModelID == id && $0.remoteDeletedAt == nil
            })
        }
        return Confirmation(relation: self, count: count, active: Set(try context.fetchIdentifiers(active)))
    }

    func productsForReassignment(in context: ModelContext, confirmation: Confirmation?) throws -> [Product] {
        let linked = try context.fetch(descriptor)
        let active = linked.filter { $0.remoteDeletedAt == nil }
        guard let confirmation, confirmation.relation == self, confirmation.count == linked.count,
              confirmation.active == Set(active.map(\.persistentModelID)) else {
            throw Task126OwnerStoreGateError.localRemoteConflictRequiresReview
        }
        return active
    }
}

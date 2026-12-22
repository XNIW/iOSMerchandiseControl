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

import Foundation
import SwiftData

/// Offset e dimensioni si riferiscono ai risultati, mai ai candidati grezzi.
nonisolated struct CatalogWindow: Equatable, Sendable {
    static let step = 20
    static let maximum = 100
    static let block = 128
    var offset = 0
    var limit = step

    /// During deceleration List can skip the fifth row from the end or
    /// display the last row first. Any row in that band is a valid hint.
    static func approachesEnd<Row, ID: Equatable>(_ id: ID, in rows: [Row], by key: KeyPath<Row, ID>) -> Bool {
        rows.count >= 5 && rows.suffix(5).contains { $0[keyPath: key] == id }
    }

    mutating func forward() {
        if limit < Self.maximum { limit += Self.step } else { offset += Self.step }
    }

    mutating func backward() { offset = max(0, offset - Self.step) }

    // Il confronto localizzato predefinito ordina “2” prima di “10”.
    // Pagine, ricerca e risoluzione devono seguire lo stesso ordine del
    // cursore remoto e del confronto sul barcode usato per l'ancora.
    private static var barcodeOrder: SortDescriptor<Product> {
        SortDescriptor(\Product.barcode, comparator: .lexical)
    }

    // I record ritirati restano nel negozio per la sincronizzazione.
    // Escluderli prima di contare e limitare evita buchi tra le pagine.
    static var active: FetchDescriptor<Product> {
        FetchDescriptor(predicate: #Predicate<Product> { $0.remoteDeletedAt == nil },
                        sortBy: [Self.barcodeOrder])
    }

    static func allActive(_ rows: [Product]) -> Bool {
        rows.allSatisfy { $0.modelContext != nil && !$0.isDeleted && $0.remoteDeletedAt == nil }
    }

    var descriptor: FetchDescriptor<Product> {
        var request = Self.active
        request.fetchOffset = offset
        request.fetchLimit = limit + 1
        return request
    }

    struct Filter: Equatable, Sendable {
        let term: String
        let allowed: Set<UUID>?
        let exact: Data?

        init(_ text: String, allowed: Set<UUID>? = nil, exact: Data? = nil) {
            self.exact = exact
            term = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                .precomposedStringWithCanonicalMapping
            self.allowed = allowed
        }

        var unrestricted: Bool { exact == nil && term.isEmpty && allowed == nil }

        func includes(_ product: Product) -> Bool {
            guard product.remoteDeletedAt == nil else { return false }
            if let allowed, product.remoteID.map(allowed.contains) != true { return false }
            if let exact { return product.databaseRowID == exact }
            if term.isEmpty { return true }
            func contains(_ value: String?) -> Bool {
                value?.lowercased().precomposedStringWithCanonicalMapping
                    .range(of: term, options: .literal) != nil
            }
            return contains(product.barcode) || contains(product.itemNumber)
                || contains(product.productName) || contains(product.secondProductName)
                || contains(product.supplier?.name) || contains(product.category?.name)
        }
    }

    /// Solo per il passo successivo della stessa ricerca. Il primo candidato
    /// non mostrato è anche il riscontro del confine nel nuovo contesto.
    struct Continuation: Sendable {
        fileprivate let filter: Filter
        fileprivate let window: CatalogWindow
        fileprivate let overlapping: [String]
        fileprivate let offset: Int
        fileprivate let first: Data
    }

    struct Page: Sendable {
        let codes: [String]
        let hasNext: Bool
        let total: Int?
        let read: Int
        let window: CatalogWindow
        var continuation: Continuation?

        func resolve(in context: ModelContext) throws -> [Product] {
            guard !codes.isEmpty else { return [] }
            let keys = codes
            var request = FetchDescriptor<Product>(predicate: #Predicate { $0.remoteDeletedAt == nil && keys.contains($0.barcode) },
                                                   sortBy: [CatalogWindow.barcodeOrder])
            request.fetchLimit = keys.count
            let rows = try context.fetch(request)
            guard rows.map(\.databaseRowID) == keys.map({ Data($0.utf8) }) else { throw Issue.changed }
            return rows
        }
    }

    enum Issue: Error { case changed }

    // Il confronto finale rimane letterale e indipendente dalla lingua.
    // Una sottostringa ASCII necessaria è un prefiltro, non un risultato.
    // I e K hanno anche forme Unicode non ASCII. Per gli ideogrammi
    // consideriamo pure i caratteri di compatibilità equivalenti in NFC.
    private static let variants: [Unicode.Scalar: [String]] = {
        var result: [Unicode.Scalar: [String]] = [:]
        for range in [0xF900...0xFAFF, 0x2F800...0x2FA1F] {
            for number in range {
                guard let scalar = Unicode.Scalar(number) else { continue }
                let unified = String(scalar).precomposedStringWithCanonicalMapping
                guard let key = unified.unicodeScalars.first, key != scalar else { continue }
                result[key, default: []].append(String(scalar))
            }
        }
        return result
    }()

    static func textCandidates(_ term: String) -> FetchDescriptor<Product>? {
        let run = term.utf8.split { !(97...122).contains($0) || $0 == 105 || $0 == 107 }
            .max(by: { $0.count < $1.count })
        let primary: String
        var alternative: String?
        if let run {
            primary = String(decoding: run.prefix(12), as: UTF8.self)
        } else if let symbol = term.unicodeScalars.first(where: { $0 == "%" || $0 == "_" }) {
            primary = String(symbol)
        } else if let han = term.unicodeScalars.first(where: {
            (0x4E00...0x9FFF).contains($0.value) && (variants[$0]?.count ?? 0) <= 1
        }) {
            primary = String(han)
            alternative = variants[han]?.first
        } else { return nil }

        return candidates(primary, alternative: alternative)
    }

    // Un unico insieme dei sei campi per il prefiltro testuale e quello numerico.
    static func candidates(_ primary: String, alternative: String? = nil) -> FetchDescriptor<Product> {
        let predicate: Predicate<Product>
        if let alternative {
            predicate = Predicate { row in
                PredicateExpressions.build_Disjunction(lhs: Self.fields(row, primary),
                                                       rhs: Self.fields(row, alternative))
            }
        } else {
            predicate = Predicate { row in Self.fields(row, primary) }
        }
        return FetchDescriptor(predicate: predicate, sortBy: [Self.barcodeOrder])
    }

    private static func fields(_ product: PredicateExpressions.Variable<Product>, _ fragment: String)
        -> some StandardPredicateExpression<Bool> {
        let needle = PredicateExpressions.Value<String>(fragment)
        let barcode = PredicateExpressions.build_localizedStandardContains(
            PredicateExpressions.build_KeyPath(root: product, keyPath: \Product.barcode), needle)
        func matches(_ key: KeyPath<Product, String?> & Sendable) -> some StandardPredicateExpression<Bool> {
            let field = PredicateExpressions.build_KeyPath(root: product, keyPath: key)
            let match = PredicateExpressions.build_flatMap(field) {
                PredicateExpressions.build_localizedStandardContains($0, needle)
            }
            return PredicateExpressions.build_Equal(lhs: match, rhs: PredicateExpressions.Value<Bool?>(true))
        }
        let codes = PredicateExpressions.build_Disjunction(lhs: barcode, rhs: matches(\Product.itemNumber))
        let names = PredicateExpressions.build_Disjunction(
            lhs: matches(\Product.productName), rhs: matches(\Product.secondProductName))
        func related<T>(_ key: KeyPath<Product, T?> & Sendable,
                        name: KeyPath<T, String> & Sendable) -> some StandardPredicateExpression<Bool> {
            let relation = PredicateExpressions.build_KeyPath(root: product, keyPath: key)
            let match = PredicateExpressions.build_flatMap(relation) {
                PredicateExpressions.build_localizedStandardContains(
                    PredicateExpressions.build_KeyPath(root: $0, keyPath: name), needle)
            }
            return PredicateExpressions.build_Equal(lhs: match, rhs: PredicateExpressions.Value<Bool?>(true))
        }
        let labels = PredicateExpressions.build_Disjunction(
            lhs: related(\Product.supplier, name: \Supplier.name),
            rhs: related(\Product.category, name: \ProductCategory.name))
        let direct = PredicateExpressions.build_Disjunction(lhs: codes, rhs: names)
        return PredicateExpressions.build_Disjunction(lhs: direct, rhs: labels)
    }

    /// Solo i codici passano dal contesto di lettura alla vista.
    func search(in context: ModelContext, filter: Filter, anchor: Data? = nil,
                resuming cursor: Continuation? = nil) throws -> Page {
        try Task.checkCancellation()
        if filter.allowed?.isEmpty == true {
            return Page(codes: [], hasNext: false, total: 0, read: 0, window: CatalogWindow())
        }
        if let exact = filter.exact {
            guard let code = String(data: exact, encoding: .utf8) else { throw Issue.changed }
            var scan = FetchDescriptor<Product>(predicate: #Predicate { $0.barcode == code })
            scan.fetchLimit = 2
            let rows = try context.fetch(scan)
            guard rows.count < 2 else { throw Issue.changed }
            let codes = rows.filter(filter.includes).map(\.barcode)
            return Page(codes: codes, hasNext: false, total: codes.count, read: rows.count, window: CatalogWindow())
        }
        if filter.unrestricted {
            var window = self
            if let anchor, let barcode = String(data: anchor, encoding: .utf8) {
                let previous = try context.fetchCount(FetchDescriptor<Product>(predicate: #Predicate { $0.remoteDeletedAt == nil && $0.barcode < barcode }))
                if previous < offset || previous >= offset + limit {
                    window.offset = max(0, previous - Self.step / 2)
                }
            }
            let rows = try context.fetch(window.descriptor)
            let total = window.offset == 0 && rows.count <= window.limit
                ? rows.count : try context.fetchCount(Self.active)
            return Page(codes: rows.prefix(window.limit).map(\.barcode), hasNext: rows.count > window.limit,
                        total: total, read: rows.count, window: window)
        }

        let narrowed = DatabaseView.searchCandidates(for: filter.term)
        var request = narrowed ?? Self.textCandidates(filter.term) ?? Self.active
        let resume = anchor == nil && cursor?.window == self && cursor?.filter == filter ? cursor : nil
        var codes = resume?.overlapping ?? []
        var hits = resume == nil ? 0 : offset + codes.count
        var read = 0
        var next: Continuation?
        // Per i filtri numerici selettivi si può mostrare anche il totale esatto.
        // Il conteggio non mantiene in vita i modelli delle pagine precedenti.
        let countAll = narrowed != nil && self == CatalogWindow()
        // Il valore di ritorno può appartenere a una generazione precedente.
        // Conserviamo dieci risultati prima dell'ancora, mai l'intera ricerca.
        var window = self
        var waitingForAnchor = anchor != nil
        var preceding: [String] = []
        while true {
            try Task.checkCancellation()
            let start = (resume?.offset ?? 0) + read
            let batch = resume != nil && read == 0 ? Self.step + 1 : Self.block
            request.fetchOffset = start
            request.fetchLimit = batch
            let rows = try context.fetch(request)
            if let resume, read == 0,
               rows.first?.databaseRowID != resume.first || rows.first.map(filter.includes) != true {
                // Il prefiltro non ha più la stessa frontiera. Rileggere la
                // finestra originale senza riusare i codici precedenti.
                let fresh = try search(in: context, filter: filter)
                return Page(codes: fresh.codes, hasNext: fresh.hasNext, total: fresh.total,
                            read: rows.count + fresh.read, window: fresh.window, continuation: fresh.continuation)
            }
            read += rows.count
            for (index, row) in rows.enumerated() where filter.includes(row) {
                if waitingForAnchor {
                    if row.databaseRowID == anchor {
                        waitingForAnchor = false
                        if hits < offset || hits >= offset + limit {
                            window.offset = hits - preceding.count
                            codes = preceding
                        }
                    } else {
                        if preceding.count == Self.step / 2 { preceding.removeFirst() }
                        preceding.append(row.barcode)
                    }
                }
                if anchor == nil && hits == window.offset + window.limit {
                    var following = window
                    following.forward()
                    next = Continuation(filter: filter, window: following,
                        overlapping: Array(codes.dropFirst(following.offset - window.offset)),
                        offset: start + index, first: row.databaseRowID)
                }
                if hits >= window.offset && codes.count < window.limit { codes.append(row.barcode) }
                hits += 1
                if !countAll && !waitingForAnchor && hits > window.offset + window.limit {
                    return Page(codes: codes, hasNext: true, total: nil, read: read, window: window, continuation: next)
                }
            }
            if rows.count < batch { break }
        }
        return Page(codes: codes, hasNext: hits > window.offset + window.limit, total: hits, read: read, window: window, continuation: next)
    }

    func read(container: ModelContainer, filter: Filter, anchor: Data?,
              resuming cursor: Continuation? = nil) async throws -> Page {
        let task = Task.detached(priority: .userInitiated) {
            let context = ModelContext(container)
            context.autosaveEnabled = false
            return try search(in: context, filter: filter, anchor: anchor, resuming: cursor)
        }
        return try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
    }
}

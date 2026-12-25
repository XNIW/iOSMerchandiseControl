import Foundation
import XCTest
@testable import iOSMerchandiseControl

final class CatalogProductReceiptTests: XCTestCase {
    func testOnlyMatchingOperationCanConfirmOrRejectAnEdit() throws {
        let version = "2026-12-25T09:00:00.000001Z"
        let payload = SyncAutomaticProductUpdatePayload(barcode: nil, itemNumber: nil, productName: nil,
            secondProductName: nil, purchasePrice: nil, retailPrice: 1950, supplierID: nil,
            categoryID: nil, stockQuantity: 4.125, deletedAt: nil)
        let request = CatalogProductRequest(p_operation: UUID(), p_owner: UUID(), p_shop: UUID(), p_product: UUID(),
            p_device: "A", p_expected: version, p_effective: "2026-12-25T09:00:00.123Z",
            p_patch: try SyncCatalogConditionalProductWirePayload(payload: payload,
                changedFields: ["retailPrice", "categoryID", "stockQuantity"]))
        func encode(_ fields: [String: Any]) throws -> Data {
            try JSONSerialization.data(withJSONObject: fields)
        }
        let row: [String: Any] = [
            "id": request.p_product.uuidString, "owner_user_id": request.p_owner.uuidString,
            "shop_id": request.p_shop.uuidString, "barcode": "00001", "retail_price": 1950,
            "stock_quantity": 4.125, "updated_at": "2026-12-25T09:00:01.000001+00:00"
        ]
        let receipt: [String: Any] = [
            "operation_id": request.p_operation.uuidString, "owner_user_id": request.p_owner.uuidString,
            "shop_id": request.p_shop.uuidString, "product_id": request.p_product.uuidString, "device_id": "A",
            "expected_at": "2026-12-25T09:00:00.000001+00:00", "effective_at": "2026-12-25T10:00:00.123+01:00",
            "patch": ["retail_price": 1950, "stock_quantity": 4.125, "category_id": NSNull()] as [String: Any],
            "status": "applied", "product": row
        ]
        let first = try request.validated(encode(receipt))
        XCTAssertEqual(first.retailPrice, 1950)
        XCTAssertEqual(first.stockQuantity, 4.125)
        XCTAssertEqual(first.barcode, "00001")
        XCTAssertEqual(try request.validated(encode(receipt)).updatedAt, first.updatedAt)
        XCTAssertThrowsError(try request.validated(Data("[]".utf8)))
        XCTAssertThrowsError(try request.validated(Data()))
        for key in receipt.keys {
            var changed = receipt
            changed.removeValue(forKey: key)
            XCTAssertThrowsError(try request.validated(encode(changed)), key)
        }
        var stale = receipt
        stale["status"] = "stale"
        stale.removeValue(forKey: "product")
        XCTAssertThrowsError(try request.validated(encode(stale))) { error in
            XCTAssertEqual((error as? SyncCatalogWriteRejectedWithoutCommit)?.sqlstate, "catalog_receipt_stale_v1")
        }
        for (key, value) in [("operation_id", UUID().uuidString), ("shop_id", UUID().uuidString),
                             ("product_id", UUID().uuidString), ("device_id", "B"),
                             ("expected_at", "2026-12-25T09:00:00.000002Z")] {
            var changed = stale
            changed[key] = value
            XCTAssertThrowsError(try request.validated(encode(changed))) { error in
                XCTAssertFalse(error is SyncCatalogWriteRejectedWithoutCommit, key)
            }
        }
        let unit = CatalogProductRequest(p_operation: request.p_operation, p_owner: request.p_owner,
            p_shop: request.p_shop, p_product: request.p_product, p_device: request.p_device,
            p_expected: request.p_expected, p_effective: request.p_effective,
            p_patch: try SyncCatalogConditionalProductWirePayload(payload: .init(barcode: nil,
                itemNumber: nil, productName: nil, secondProductName: nil, purchasePrice: nil, retailPrice: 1,
                supplierID: nil, categoryID: nil, stockQuantity: nil, deletedAt: nil), changedFields: ["retailPrice"]))
        for malformed: Any in [true, "1", NSNull(), 1.00001] as [Any] {
            var wrongType = stale
            wrongType["patch"] = ["retail_price": malformed]
            XCTAssertThrowsError(try unit.validated(encode(wrongType))) {
                XCTAssertFalse($0 is SyncCatalogWriteRejectedWithoutCommit)
            }
        }
        stale["patch"] = ["retail_price": 1850]
        XCTAssertThrowsError(try request.validated(encode(stale))) { error in
            XCTAssertFalse(error is SyncCatalogWriteRejectedWithoutCommit)
        }
    }

    func testExtraHistoryRejectsCrossStorePagesAndKeepsSameSecondOrderInCache() throws {
        let shop = UUID(), product = UUID()
        let at = "2026-12-25T10:00:00.123Z"
        func row(_ ordinal: Int64, _ value: Double, projected: Bool = false) -> AdditionalCatalogPrice {
            AdditionalCatalogPrice(ordinal: ordinal, operation_id: UUID(), id: UUID(), shop_id: shop,
                product_id: product, type: "RETAIL", price: value, effective_at: at, accepted_at: at,
                projected: projected)
        }
        var history = AdditionalCatalogHistory(shop: shop, product: product)
        try history.append([row(2, 1850)])
        try history.append([row(1, 1650)])
        XCTAssertEqual(history.cursor, 1)
        XCTAssertEqual(history.rows.map { $0.price }, [1850, 1650])
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try history.store(url)
        var read = AdditionalCatalogHistory(shop: shop, product: product)
        try read.restore(url)
        XCTAssertEqual(read.rows.map { $0.id }, history.rows.map { $0.id })
        XCTAssertThrowsError(try read.append([history.rows[0]]))
        var other = AdditionalCatalogHistory(shop: UUID(), product: product)
        XCTAssertThrowsError(try other.restore(url))
        var otherProduct = AdditionalCatalogHistory(shop: shop, product: UUID())
        XCTAssertThrowsError(try otherProduct.restore(url))
        var invalid = AdditionalCatalogHistory(shop: shop, product: product)
        XCTAssertThrowsError(try invalid.append([row(1, 1, projected: true)]))
        XCTAssertThrowsError(try invalid.append([row(1, .nan)]))
    }
}

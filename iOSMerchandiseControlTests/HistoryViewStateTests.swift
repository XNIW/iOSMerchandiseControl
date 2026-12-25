import XCTest
@testable import iOSMerchandiseControl

final class HistoryViewStateTests: XCTestCase {
    func testHistoryViewDefaultsToAllSessionsWithoutDatePredicate() throws {
        let source = try historyViewSource()

        XCTAssertTrue(source.contains("@Query(\n        sort: \\HistoryEntry.timestamp,\n        order: .reverse\n    )"))
        XCTAssertTrue(source.contains("@State private var selectedDateFilter: DateFilter = .all"))
        XCTAssertFalse(source.contains("@Query(filter:"))
    }

    @MainActor
    func testManualInventoryUsesPersistedEmptyGridAndRejectsConcurrentRowChanges() throws {
        let entry = HistoryEntry(id: "manual_1", isManualEntry: true)
        let empty = entry.evaluateJSONDecodeSnapshot()
        let fields = ["data", "editable", "complete"]
        XCTAssertEqual(empty.dataGrid, [])
        XCTAssertTrue(empty.permitsGridSave(over: entry.evaluateJSONDecodeSnapshot(),
                                            changedFields: fields, remoteDeleted: false))
        XCTAssertFalse(empty.permitsGridSave(over: empty, changedFields: fields, remoteDeleted: true))

        entry.data = [["barcode", "productName", "realQuantity", "RetailPrice"],
                      ["000025020000", "Product", "1", "1200"]]
        entry.editable = [["", ""], ["1", "1200"]]
        entry.complete = [false, true]
        let first = entry.evaluateJSONDecodeSnapshot()
        XCTAssertFalse(empty.permitsGridSave(over: first, changedFields: fields, remoteDeleted: false))
        XCTAssertTrue(first.permitsGridSave(over: first, changedFields: fields, remoteDeleted: false))

        entry.editable = [["", ""], ["2", "1200"]]
        let edited = entry.evaluateJSONDecodeSnapshot()
        XCTAssertFalse(first.permitsGridSave(over: edited, changedFields: fields, remoteDeleted: false))
        entry.editableJSON = Data([0xff])
        XCTAssertFalse(first.permitsGridSave(over: entry.evaluateJSONDecodeSnapshot(),
                                             changedFields: fields, remoteDeleted: false))
    }

    private func historyViewSource() throws -> String {
        let testFileURL = URL(fileURLWithPath: #filePath)
        let repositoryURL = testFileURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sourceURL = repositoryURL
            .appendingPathComponent("iOSMerchandiseControl")
            .appendingPathComponent("HistoryView.swift")
        return try String(contentsOf: sourceURL, encoding: .utf8)
    }
}

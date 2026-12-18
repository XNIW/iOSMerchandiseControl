import Foundation
import XCTest
@testable import iOSMerchandiseControl

final class DeviceInstallIDStoreTests: XCTestCase {
    func testConcurrentStoresConvergeOnOneDurableIdentity() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let legacyIdentity = UUID().uuidString.lowercased()
        fixture.defaults.set(legacyIdentity, forKey: "shop.device.install.id")
        let stores = (0..<64).map { _ in
            DeviceInstallIDStore(
                defaults: fixture.defaults,
                durableURL: fixture.durableURL
            )
        }

        let identities = try await withThrowingTaskGroup(of: String.self) { group in
            for store in stores {
                group.addTask {
                    try store.requireDeviceInstallID()
                }
            }
            var values: [String] = []
            for try await value in group { values.append(value) }
            return values
        }

        XCTAssertEqual(Set(identities), [legacyIdentity])
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.durableURL.path))
        XCTAssertEqual(
            try DeviceInstallIDStore(
                defaults: fixture.defaults,
                durableURL: fixture.durableURL
            ).requireDeviceInstallID(),
            legacyIdentity
        )
    }

    func testLegacyPreferenceIdentityMigratesToDurableFileWithoutRotation() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let legacyIdentity = UUID().uuidString.lowercased()
        fixture.defaults.set(legacyIdentity, forKey: "shop.device.install.id")

        let identity = try DeviceInstallIDStore(
            defaults: fixture.defaults,
            durableURL: fixture.durableURL
        ).requireDeviceInstallID()

        XCTAssertEqual(identity, legacyIdentity)
        fixture.defaults.removeObject(forKey: "shop.device.install.id")
        XCTAssertEqual(
            try DeviceInstallIDStore(
                defaults: fixture.defaults,
                durableURL: fixture.durableURL
            ).requireDeviceInstallID(),
            legacyIdentity
        )
        XCTAssertEqual(
            fixture.defaults.string(forKey: "shop.device.install.id"),
            legacyIdentity
        )

        // The preexisting v1 bytes use the legacy lowercase hex format.
        // Include non-ASCII UTF-8 so byte-length framing and case matter.
        let oldFixture = try makeFixture()
        defer { oldFixture.cleanup() }
        let oldIdentity = "Legacy-É-设备-123"
        let oldRecord = Data(#"{"checksum":"cb744bb0aef6e019def6e1846dd8631050329c0404aa5da564aee9d603d0ec90","deviceIdentifier":"Legacy-É-设备-123","schemaVersion":"device-install-identity-v1"}"#.utf8)
        try FileManager.default.createDirectory(at: oldFixture.durableURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try oldRecord.write(to: oldFixture.durableURL)
        XCTAssertEqual(try DeviceInstallIDStore(defaults: oldFixture.defaults,
                                               durableURL: oldFixture.durableURL).requireDeviceInstallID(), oldIdentity)
        XCTAssertEqual(try Data(contentsOf: oldFixture.durableURL), oldRecord)
        XCTAssertEqual(oldFixture.defaults.string(forKey: "shop.device.install.id"), oldIdentity)
        XCTAssertEqual(DeviceInstallIDStore.identityHash(for: " \(oldIdentity)\n"),
                       "47abc08befca5799a6cf36c9484ec46318d096011129d2afbdd6aadac44f9f5f")
        XCTAssertEqual(AccountBindingStore.redactedAccountHash(for: " \(oldIdentity)\n"),
                       "c6e90a29d42e83040a7889cb3652302cc5310302ea4b3695a6ef7b6f0d60879a")
    }

    func testCorruptDurableIdentityFailsClosedWithoutOverwritingIt() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let legacyIdentity = UUID().uuidString.lowercased()
        fixture.defaults.set(legacyIdentity, forKey: "shop.device.install.id")
        try FileManager.default.createDirectory(
            at: fixture.durableURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let corrupt = Data("{\"schemaVersion\":\"invalid\"}".utf8)
        try corrupt.write(to: fixture.durableURL)

        XCTAssertThrowsError(
            try DeviceInstallIDStore(
                defaults: fixture.defaults,
                durableURL: fixture.durableURL
            ).requireDeviceInstallID()
        ) { error in
            XCTAssertEqual(error as? DeviceInstallIDStoreError, .invalidDurableIdentity)
        }
        XCTAssertEqual(try Data(contentsOf: fixture.durableURL), corrupt)
        XCTAssertEqual(
            fixture.defaults.string(forKey: "shop.device.install.id"),
            legacyIdentity
        )
    }

    func testDurableIdentityWinsPreferenceMismatchAndRepairsMirror() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let durableIdentity = UUID().uuidString.lowercased()
        fixture.defaults.set(durableIdentity, forKey: "shop.device.install.id")
        XCTAssertEqual(
            try DeviceInstallIDStore(
                defaults: fixture.defaults,
                durableURL: fixture.durableURL
            ).requireDeviceInstallID(),
            durableIdentity
        )

        fixture.defaults.set(UUID().uuidString.lowercased(), forKey: "shop.device.install.id")
        XCTAssertEqual(
            try DeviceInstallIDStore(
                defaults: fixture.defaults,
                durableURL: fixture.durableURL
            ).requireDeviceInstallID(),
            durableIdentity
        )
        XCTAssertEqual(
            fixture.defaults.string(forKey: "shop.device.install.id"),
            durableIdentity
        )
    }

    func testSymlinkDurableIdentityIsRejected() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let identity = UUID().uuidString.lowercased()
        fixture.defaults.set(identity, forKey: "shop.device.install.id")
        _ = try DeviceInstallIDStore(
            defaults: fixture.defaults,
            durableURL: fixture.durableURL
        ).requireDeviceInstallID()

        let targetURL = fixture.root.appendingPathComponent("redirected-install-id")
        try FileManager.default.moveItem(at: fixture.durableURL, to: targetURL)
        try FileManager.default.createSymbolicLink(
            at: fixture.durableURL,
            withDestinationURL: targetURL
        )

        XCTAssertThrowsError(
            try DeviceInstallIDStore(
                defaults: fixture.defaults,
                durableURL: fixture.durableURL
            ).requireDeviceInstallID()
        ) { error in
            XCTAssertEqual(error as? DeviceInstallIDStoreError, .invalidDurableIdentity)
        }
    }

    private func makeFixture() throws -> DeviceInstallIDFixture {
        let suiteName = "DeviceInstallIDStoreTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("DeviceInstallIDStore-\(UUID().uuidString)", isDirectory: true)
        return DeviceInstallIDFixture(
            defaults: defaults,
            suiteName: suiteName,
            root: root,
            durableURL: root.appendingPathComponent("identity/install-id")
        )
    }
}

private struct DeviceInstallIDFixture {
    let defaults: UserDefaults
    let suiteName: String
    let root: URL
    let durableURL: URL

    func cleanup() {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: root)
    }
}

import Foundation
import Testing
@testable import HealthBridgeCompanionCore

@Suite("Mailbox V1 secure locator")
struct MailboxLocatorV1Tests {
    private let receiver = "0123456789abcdef0123456789abcdef"
    private let device = "fedcba9876543210fedcba9876543210"

    @Test("revalidates directory identity and atomically repairs private locator metadata")
    func recoverAndRevalidateReplacedDirectory() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let manager = LocatorFileManager(fixture: fixture)
        func resolve() throws -> MailboxResolvedLocatorV1 {
            try MailboxLocatorV1.resolve(receiverComponent: receiver, deviceComponent: device, fileManager: manager)
        }
        let record = fixture.localRecord
        let directory = record.deletingLastPathComponent()
        let first = try resolve()
        let original = try Data(contentsOf: record)
        let object = try #require(JSONSerialization.jsonObject(with: original) as? [String: Any])
        #expect(object["relative_device_path"] as? String == "HealthBridgeMailbox/v1/\(receiver)/\(device)")
        #expect(try permissions(of: directory) == 0o700)
        #expect(try permissions(of: record) == 0o600)

        let lane = try #require(first.lanes[.acks])
        try manager.moveItem(at: lane, to: fixture.root.appending(path: "old-acks"))
        try manager.createDirectory(at: lane, withIntermediateDirectories: false)
        #expect(throws: MailboxLocatorError.pathReplaced) { try MailboxLocatorV1.revalidate(first) }

        let corrupt = Data("broken".utf8)
        try corrupt.write(to: record)
        let prior = try FileHandle(forReadingFrom: record)
        defer { try? prior.close() }
        let repaired = try resolve()
        try MailboxLocatorV1.revalidate(repaired)
        #expect(try prior.readToEnd() == corrupt)
        #expect(try Data(contentsOf: record) == original)
        #expect(try permissions(of: lane) == 0o700)

        // Deny creation of a replacement while the old file remains writable.
        manager.rejectReplacement = true
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }
        #expect(throws: MailboxLocatorError.storageFailure) { try resolve() }
        #expect(try Data(contentsOf: record) == original)
        #expect(try manager.contentsOfDirectory(atPath: directory.path) == ["mailbox-locator-v1.json"])
    }

    @Test("creates only the app-owned topology and a private local record")
    func resolveWhenProviderIsAvailable() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }

        let locator = try MailboxLocatorV1.resolve(
            providerRoot: fixture.providerRoot,
            containerIdentifier: "iCloud.com.example.HealthBridgeCompanion",
            receiverComponent: receiver,
            deviceComponent: device,
            localRecordURL: fixture.localRecord
        )

        #expect(locator.relativeDevicePath == "HealthBridgeMailbox/v1/\(receiver)/\(device)")
        #expect(Set(locator.lanes.keys) == Set(MailboxLaneV1.allCases))
        for url in locator.lanes.values {
            #expect(try permissions(of: url) == 0o700)
        }
        #expect(try permissions(of: fixture.localRecord) == 0o600)
        #expect(!fixture.localRecord.path.hasPrefix(fixture.providerRoot.path + "/"))
        #expect(try FileManager.default.contentsOfDirectory(
            atPath: locator.deviceRoot.path
        ).sorted() == MailboxLaneV1.allCases.map(\.rawValue).sorted())
    }

    @Test("fails closed when the ubiquitous container is unavailable")
    func resolveWhenAccountOrContainerIsLost() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }

        #expect(throws: MailboxLocatorError.containerUnavailable) {
            try MailboxLocatorV1.resolve(
                providerRoot: nil,
                containerIdentifier: "iCloud.com.example.HealthBridgeCompanion",
                receiverComponent: receiver,
                deviceComponent: device,
                localRecordURL: fixture.localRecord
            )
        }
    }

    @Test("rejects a regular file at a lane before changing its permissions")
    func resolveWhenLaneIsRegularFile() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let manager = LocatorFileManager(fixture: fixture)
        func resolve() throws -> MailboxResolvedLocatorV1 {
            try MailboxLocatorV1.resolve(receiverComponent: receiver, deviceComponent: device, fileManager: manager)
        }
        let lane = try #require(resolve().lanes[.acks])
        try manager.removeItem(at: lane)
        let file = URL(fileURLWithPath: lane.path, isDirectory: false)
        try Data("synthetic".utf8).write(to: file)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)

        #expect(throws: MailboxLocatorError.pathNotDirectory) { try resolve() }
        #expect(try permissions(of: file) == 0o600)
    }

    @Test("detects a lane replaced by a symlink after resolution")
    func revalidateWhenLaneIsReplaced() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let locator = try MailboxLocatorV1.resolve(
            providerRoot: fixture.providerRoot,
            containerIdentifier: "iCloud.com.example.HealthBridgeCompanion",
            receiverComponent: receiver,
            deviceComponent: device,
            localRecordURL: fixture.localRecord
        )
        let delivery = try #require(locator.lanes[.deliveries])
        let replacement = fixture.root.appending(path: "replacement", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: replacement, withIntermediateDirectories: false)
        try FileManager.default.removeItem(at: delivery)
        try FileManager.default.createSymbolicLink(at: delivery, withDestinationURL: replacement)

        #expect(throws: MailboxLocatorError.pathReplaced) {
            try MailboxLocatorV1.revalidate(locator)
        }
    }

    @Test("refuses a local locator record replaced by a symlink")
    func resolveWhenLocalRecordIsSymlink() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        _ = try MailboxLocatorV1.resolve(
            providerRoot: fixture.providerRoot,
            containerIdentifier: "iCloud.com.example.HealthBridgeCompanion",
            receiverComponent: receiver,
            deviceComponent: device,
            localRecordURL: fixture.localRecord
        )
        try FileManager.default.removeItem(at: fixture.localRecord)
        try FileManager.default.createSymbolicLink(
            at: fixture.localRecord,
            withDestinationURL: fixture.providerRoot
        )

        #expect(throws: MailboxLocatorError.symbolicLink) {
            try MailboxLocatorV1.resolve(
                providerRoot: fixture.providerRoot,
                containerIdentifier: "iCloud.com.example.HealthBridgeCompanion",
                receiverComponent: receiver,
                deviceComponent: device,
                localRecordURL: fixture.localRecord
            )
        }
    }
}

private final class LocatorFileManager: FileManager {
    let fixture: Fixture
    var rejectReplacement = false

    init(fixture: Fixture) {
        self.fixture = fixture
        super.init()
    }

    override func urls(for directory: SearchPathDirectory, in domainMask: SearchPathDomainMask) -> [URL] {
        guard directory == .applicationSupportDirectory, domainMask == .userDomainMask else { return [] }
        return [fixture.root]
    }

    override func url(forUbiquityContainerIdentifier identifier: String?) -> URL? {
        fixture.providerRoot
    }

    override func setAttributes(_ attributes: [FileAttributeKey: Any], ofItemAtPath path: String) throws {
        try super.setAttributes(attributes, ofItemAtPath: path)
        if rejectReplacement, path == fixture.localRecord.deletingLastPathComponent().path {
            try super.setAttributes([.posixPermissions: 0o500], ofItemAtPath: path)
        }
    }
}

private struct Fixture {
    let root: URL
    let providerRoot: URL
    let localRecord: URL

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        providerRoot = root.appending(path: "provider", directoryHint: .isDirectory)
        localRecord = root
            .appending(path: "HealthBridgeCompanion", directoryHint: .isDirectory)
            .appending(path: "mailbox-locator-v1.json", directoryHint: .notDirectory)
        try FileManager.default.createDirectory(at: providerRoot, withIntermediateDirectories: true)
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}

private func permissions(of url: URL) throws -> Int {
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    let value = try #require(attributes[.posixPermissions] as? NSNumber)
    return value.intValue & 0o777
}

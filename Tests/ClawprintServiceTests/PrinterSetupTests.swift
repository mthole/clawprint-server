import Foundation
import Testing
import Synchronization
@testable import ClawprintService

struct PrinterSetupTests {
    private let phone = PrinterPrincipal(kind: "proxy", credential: "test", canEdit: true)
    private let browser = PrinterPrincipal(kind: "web", credential: "browser", canEdit: false)
    private let editor = PrinterPrincipal(kind: "editor", credential: "editor", canEdit: true)
    private let machine = NewPrinter(name: "Workshop", host: "192.168.10.24", serial: "EXAMPLEH2C00002", code: "EXAMPLE2")

    func fixture() throws -> (URL, Config, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let keys = root.appendingPathComponent("test-keys")
        try FileManager.default.createDirectory(at: keys, withIntermediateDirectories: true)
        var config = Config(printerHost: "192.168.10.23", printerSerial: "EXAMPLEH2C00001", accessCode: "EXAMPLE1", dataDirectory: root)
        config.apiToken = "test"
        _ = try Installation.open(config)
        let folder = root.appendingPathComponent("setup")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data(UUID().uuidString.lowercased().utf8).write(to: folder.appendingPathComponent("owner-" + phone.key))
        return (root,config,keys)
    }

    @Test func onlyApprovedSessionsCanAddAndOnlyTheirOwnerCanSeeTheResult() async throws {
        let (root,config,keys) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let probe = Mutex(0)
        let setup = PrinterSetupService(config: config, keys: keys, server: nil, probe: { _ in
            probe.withLock { $0 += 1 }
        })
        #expect(setup.access(phone) == .owner)
        #expect(setup.access(browser) == .request)
        for client in [browser, editor, PrinterPrincipal(kind: "device", credential: "other", canEdit: true)] {
            await #expect(throws: SetupFailure.denied) { _ = try await setup.add(machine, by: client) }
        }
        #expect(probe.withLock { $0 } == 0)
        let code = try await setup.request(browser)
        await #expect(throws: SetupFailure.denied) { try await setup.approve(code, by: editor) }
        try await setup.approve(code, by: phone)
        await #expect(throws: SetupFailure.expired) { try await setup.approve(code, by: phone) }
        #expect(setup.access(browser) == .approved)
        let id = try await setup.add(machine, by: browser)
        let catalog = try Installation.read(root)
        let item = try #require(catalog.printers.first(where: { $0.id == id }))
        let scope = PrinterScope(root: root, record: item, legacy: false, proxyOwner: phone.key)
        #expect(catalog.printers.count == 2)
        #expect(item.active && !item.controls && !item.usage && item.cameraMode == "on-demand")
        #expect(scope.permit(browser)?.edit == false && scope.permit(phone)?.edit == false)
        #expect(scope.permit(editor) == nil)
        #expect(!String(decoding: try JSONEncoder().encode(catalog), as: UTF8.self).contains(machine.code))
        #expect(try String(contentsOf: keys.appendingPathComponent(id + ".code"), encoding: .utf8) == machine.code)
        try Installation.checkDirectory(item, root.appendingPathComponent("printers/" + id))
        try FileManager.default.removeItem(at: root.appendingPathComponent("setup/owner-" + phone.key))
        #expect(setup.access(browser) == .request)
        #expect(scope.permit(browser) == nil)
    }

    @Test func approvalEndsWhenAnOwnerIsUnpairedOrItsSharedTokenChanges() async throws {
        let (root,config,keys) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let proxy = PrinterSetupService(config: config, keys: keys, server: nil, probe: { _ in })
        try await proxy.approve(proxy.request(browser), by: phone)
        #expect(proxy.access(browser) == .approved)
        var rotated = config
        rotated.apiToken = "changed"
        let next = PrinterSetupService(config: rotated, keys: keys, server: nil, probe: { _ in })
        #expect(next.access(browser) == .request)
        let paired = PrinterSetupService(config: config, keys: keys, server: nil, paired: true, probe: { _ in })
        let pairing = try Pairing(directory: root)
        let invite = String(repeating: "a", count: 64)
        let path = root.appendingPathComponent("pairing/invite-" + Pairing.digest(invite))
        try Data(String(Int(Date().timeIntervalSince1970) + 300).utf8).write(to: path)
        let token = try #require(try await pairing.redeem(invite))
        let device = pairing.principal(token)
        try Data(UUID().uuidString.lowercased().utf8).write(to: root.appendingPathComponent("setup/owner-" + device.key))
        try await paired.approve(paired.request(browser), by: device)
        #expect(paired.access(browser) == .approved)
        try await pairing.revoke(token)
        #expect(paired.access(browser) == .request)
        await #expect(throws: SetupFailure.denied) { _ = try await paired.add(machine, by: browser) }
    }

    @Test func interruptedSetupKeepsCommittedKeysAndRemovesOnlyUnpublishedStaging() async throws {
        let (root,config,keys) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let setup = PrinterSetupService(config: config, keys: keys, server: nil, probe: { _ in })
        let id = try await setup.add(machine, by: phone)
        let layout = try Installation.open(config)
        let journal = root.appendingPathComponent(".pending-setup")
        let uncommitted = UUID().uuidString.lowercased()
        try FileManager.default.createDirectory(at: layout.directory(uncommitted), withIntermediateDirectories: false)
        let staging = keys.appendingPathComponent(uncommitted + ".code")
        try Data("fixture".utf8).write(to: staging)
        try Data(uncommitted.utf8).write(to: journal)
        try PrinterSetupService.recover(layout, keys: keys)
        #expect(!FileManager.default.fileExists(atPath: staging.path))
        #expect(!FileManager.default.fileExists(atPath: layout.directory(uncommitted).path))
        try Data(id.utf8).write(to: journal)
        try PrinterSetupService.recover(layout, keys: keys)
        #expect(!FileManager.default.fileExists(atPath: journal.path))
        #expect(FileManager.default.fileExists(atPath: layout.directory(id).path))
        #expect(try String(contentsOf: keys.appendingPathComponent(id + ".code"), encoding: .utf8) == machine.code)
        try Data("../printers".utf8).write(to: journal)
        #expect(throws: SetupFailure.storage) { try PrinterSetupService.recover(layout, keys: keys) }
    }

    @Test func malformedOrDuplicateInputsNeverReachTheNetwork() async throws {
        let (root,config,keys) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let setup = PrinterSetupService(config: config, keys: keys, server: "192.168.10.50", probe: { _ in
            Issue.record("Unexpected network access")
        })
        for host in ["127.0.0.1","8.8.8.8","169.254.169.254","10.0.0.1:8080","192.168.10.50",
                     "192.168.10.23","192.168.001.010","10.1.1.1/24","::1","printer.local","10.0.0.0\n"] {
            var bad = machine
            bad.host = host
            await #expect(throws: SetupFailure.self) { _ = try await setup.add(bad, by: phone) }
        }
        var bad = machine
        bad.serial = config.printerSerial.lowercased()
        await #expect(throws: SetupFailure.duplicate) { _ = try await setup.add(bad, by: phone) }
        bad = machine
        bad.code = "password&bad"
        await #expect(throws: SetupFailure.invalid) { _ = try await setup.add(bad, by: phone) }
        bad = machine
        bad.name = "   "
        await #expect(throws: SetupFailure.invalid) { _ = try await setup.add(bad, by: phone) }
        #expect(try Installation.read(root).printers.count == 1)
    }

    @Test func wrongCodeOrRevocationLeavesNoPrinterOrCredentials() async throws {
        let (root,config,keys) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let denied = PrinterSetupService(config: config, keys: keys, server: nil, probe: { _ in throw SetupFailure.unreachable })
        await #expect(throws: SetupFailure.unreachable) { _ = try await denied.add(machine, by: phone) }
        let marker = root.appendingPathComponent("setup/owner-" + phone.key)
        let revoked = PrinterSetupService(config: config, keys: keys, server: nil, probe: { _ in
            try FileManager.default.removeItem(at: marker)
        })
        await #expect(throws: SetupFailure.denied) { _ = try await revoked.add(machine, by: phone) }
        #expect(try Installation.read(root).printers.count == 1)
        #expect(try FileManager.default.contentsOfDirectory(atPath: keys.path).isEmpty)
    }
}

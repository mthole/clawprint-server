import Foundation
import Hummingbird
import HummingbirdTesting
import Testing
@testable import ClawprintService

struct PersonalityTests {
    private let phone = PrinterPrincipal(kind: "proxy", credential: "test", canEdit: true)
    private let browser = PrinterPrincipal(kind: "web", credential: "viewer", canEdit: false)
    private let pack = DisplayPack(name: "Workshop", welcome: "Hi", adhesion: "Look", camera: "Offline", finished: "Done")

    @Test func boundedDisplayDataHasNoFilesOrNetworkReferences() throws {
        var p = pack
        #expect(p.valid)
        p.frames = [1, 2, 0, 3]
        #expect(!p.valid)
        p.rgba = Data(repeating: 0, count: 384 * 384 * 4)
        #expect(p.valid)
        p.frames = [0, 1, 2, 4]
        #expect(!p.valid)
        p.frames = nil
        #expect(!p.valid)
        p.rgba = Data(repeating: 255, count: 192 * 192 * 4)
        #expect(p.valid)
        p.rgba = Data("<svg/>".utf8)
        #expect(!p.valid)
        p = pack
        p.camera = String(repeating: "a", count: 53)
        #expect(!p.valid)
        p = pack
        p.adhesion = "No\nnewlines"
        #expect(!p.valid)
        p = pack
        p.name = "Hello\u{202e}there"
        #expect(!p.valid)
        p.name = "../hi"
        #expect(!p.valid)
        p = .init(name: "No lines", welcome: "", adhesion: "", camera: "", finished: "")
        #expect(!p.valid)
    }

    @Test func aDamagedOrMisplacedRecordDoesNotEnableLocalFallbackOrOverwrites() async throws {
        let (root,_,_) = try PrinterSetupTests().fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try #require(try Installation.read(root).printers.first)
        let scope = PrinterScope(root: root, record: first, legacy: true, proxyOwner: phone.key)
        let permit = try #require(scope.permit(phone))
        let voice = PrinterPersonality(scope: scope)
        let original = try await voice.view(permit)
        let target = try #require(original.target)
        let valid = try await voice.update(pack, target: target, permit: permit)
        let url = root.appendingPathComponent("printers/" + scope.id + "/personality.json")
        let wrong = PrinterPersonality.Document(id: UUID().uuidString, revision: valid.revision, pack: pack)
        for data in [Data("invalid".utf8), try JSONEncoder().encode(wrong)] {
            try data.write(to: url)
            let restarted = PrinterPersonality(scope: scope)
            let state = await restarted.summary
            #expect(state.unavailable == true && state.name == nil)
            #expect(await restarted.summary.revision == state.revision)
            do {
                _ = try await restarted.view(permit)
                Issue.record("Damaged record must be unavailable")
            } catch let error as HTTPError {
                #expect(error.status == .serviceUnavailable)
            }
            await #expect(throws: HTTPError.self) { _ = try await restarted.update(nil, target: target, permit: permit) }
            #expect(try Data(contentsOf: url) == data)
        }
    }

    @Test func theAdminCanChangeOnePersonalityWithoutMachineControls() async throws {
        let (root,config,keys) = try PrinterSetupTests().fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let setup = PrinterSetupService(config: config, keys: keys, server: nil, probe: { _ in })
        try await setup.approve(setup.request(browser), by: phone)
        let second = try await setup.add(.init(name: "Workshop", host: "192.168.10.24",
            serial: "EXAMPLEH2C00002", code: "EXAMPLE2"), by: phone)
        let catalog = try Installation.read(root)
        let first = try #require(catalog.printers.first { $0.id != second })
        let extra = try #require(catalog.printers.first { $0.id == second })
        let a = PrinterScope(root: root, record: first, legacy: true, proxyOwner: phone.key)
        let b = PrinterScope(root: root, record: extra, legacy: false, proxyOwner: phone.key)
        let original = PrinterPersonality(scope: a)
        let other = PrinterPersonality(scope: b)
        let permit = try #require(b.permit(phone))
        let reader = try #require(b.permit(browser))
        #expect(!permit.edit)
        let start = try await other.view(permit)
        let target = try #require(start.target)
        #expect(try await other.view(reader).target == nil)
        let previous = try await original.view(#require(a.permit(phone)))
        #expect(previous.target != start.target)
        await #expect(throws: HTTPError.self) { _ = try await other.update(pack, target: target, permit: reader) }
        await #expect(throws: HTTPError.self) { _ = try await other.update(pack, target: previous.target!, permit: permit) }
        let current = try await other.update(pack, target: target, permit: permit)
        #expect(current.revision != start.revision)
        #expect(try await other.view(reader).pack == pack)
        #expect(try await original.view(#require(a.permit(phone))).pack == nil)
        await #expect(throws: HTTPError.self) { _ = try await other.update(nil, target: target, permit: permit) }
        let restarted = PrinterPersonality(scope: b)
        #expect(try await restarted.view(permit).pack == pack)
        let quiet = try await restarted.update(nil, target: #require(current.target), permit: permit)
        #expect(quiet.pack == nil)
        #expect(try await PrinterPersonality(scope: b).view(reader).pack == nil)
        let owner = root.appendingPathComponent("setup/owner-" + phone.key)
        try FileManager.default.removeItem(at: owner)
        await #expect(throws: HTTPError.self) { _ = try await restarted.view(reader) }
        #expect(try await restarted.view(permit).target == nil)
        try Data(UUID().uuidString.lowercased().utf8).write(to: owner)
        await #expect(throws: HTTPError.self) { _ = try await restarted.update(pack, target: quiet.target!, permit: permit) }
    }
}

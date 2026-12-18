import BambuKit
import Foundation
import Testing
@testable import ClawprintService

struct InstallationTests {
    private func temporary() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    @Test(arguments: [Installation.Step.staged, .published])
    func upgradeCanResumeOnEitherSideOfPublication(_ stop: Installation.Step) async throws {
        let root = try temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        let config = Config(printerHost: "fixture", printerSerial: "EXAMPLEH2C00001",
                            accessCode: UUID().uuidString, dataDirectory: root)
        let viewer = try Viewers(directory: root)
        let device = try DeviceStore(directory: root)
        try await device.setChannel("fixture-channel", for: .sandbox)
        let event = PrinterEvent(kind: .finished, at: Date(), jobName: "Planter")
        try await EventLog(directory: root).append(event)
        var ledger = FilamentBook()
        ledger.ui.rolls["0:0"] = .init(name: "Indigo", type: "PLA", color: "001122FF", capacity: 1000, grams: 275)
        ledger.ui.autoDry = true
        ledger.ui.units = [0]
        ledger.cycles["0"] = .init(coolingUntil: 125, active: true)
        ledger.lastCounted = 44
        ledger.log("Review this swap", review: true)
        let original = root.appendingPathComponent("filament.json")
        try JSONEncoder().encode(ledger).write(to: original)
        let frame = root.appendingPathComponent("snapshots")
        try FileManager.default.createDirectory(at: frame, withIntermediateDirectories: true)
        try Data([12, 34]).write(to: frame.appendingPathComponent("test.jpg"))
        struct Interrupt: Error {}
        #expect(throws: Interrupt.self) {
            _ = try Installation.open(config) { if $0 == stop { throw Interrupt() } }
        }
        let committed = root.appendingPathComponent("printers.json")
        #expect(FileManager.default.fileExists(atPath: committed.path) == (stop == .published))
        if stop == .published {
            // A committed namespace must never be re-seeded from the old ledger.
            try Data("bad old data".utf8).write(to: original)
        }
        let first = try Installation.open(config)
        let second = try Installation.open(config)
        #expect(first.manifest == second.manifest)
        #expect(first.manifest.printers.count == 1)
        let dir = first.directory(first.manifest.legacyPrinterID)
        let migrated = try JSONDecoder().decode(FilamentBook.self, from: Data(contentsOf: dir.appendingPathComponent("filament.json")))
        #expect(migrated == ledger)
        let copied = try DeviceStore(directory: dir)
        #expect(await copied.state.channels[.sandbox] == "fixture-channel")
        #expect(try await EventLog(directory: dir).all().map(\.id) == [event.id])
        #expect(try Data(contentsOf: dir.appendingPathComponent("snapshots/test.jpg")) == Data([12, 34]))
        #expect(try Viewers(directory: root).instanceID == viewer.instanceID)
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("viewers").path))
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("pairing").path))
        #expect(try !String(contentsOf: committed, encoding: .utf8).contains(config.accessCode))
    }

    @Test func refuseChangedIdentityOrMissingRegistry() throws {
        let root = try temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        var config = Config(printerHost: "fixture", printerSerial: "EXAMPLEH2C00001",
                            accessCode: UUID().uuidString, dataDirectory: root)
        let current = try Installation.open(config)
        config.printerHost = "new-host"
        #expect(try Installation.open(config).manifest == current.manifest)
        config.printerSerial = "EXAMPLEH2C00002"
        #expect(throws: Installation.Failure.self) { _ = try Installation.open(config) }
        config.printerSerial = "EXAMPLEH2C00001"
        let url = root.appendingPathComponent("printers.json")
        try Data("{}".utf8).write(to: url)
        #expect(throws: (any Error).self) { _ = try Installation.open(config) }
        try FileManager.default.removeItem(at: url)
        #expect(throws: Installation.Failure.self) { _ = try Installation.open(config) }
    }

    @Test func rejectUnreadableLedgerBeforeCommit() throws {
        let root = try temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        let config = Config(printerHost: "fixture", printerSerial: "EXAMPLEH2C00001",
                            accessCode: UUID().uuidString, dataDirectory: root)
        try Data("broken".utf8).write(to: root.appendingPathComponent("filament.json"))
        #expect(throws: (any Error).self) { _ = try Installation.open(config) }
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("printers.json").path))
    }
    @Test func identicalJobsCannotShareAReceipt() async throws {
        let root = try temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        let instant = Date(timeIntervalSince1970: 150)
        let printer = StandaloneTests().print()
        var book = FilamentBook()
        book.ui.trackingOwned = true
        book.ui.rolls["0:0"] = .init(name:"Indigo",type:"PLA",color:"001122FF",capacity:1000,grams:300)
        let a = PrinterRecord(serialDigest: PrinterRecord.digest("EXAMPLEH2C00001"))
        let b = PrinterRecord(serialDigest: PrinterRecord.digest("EXAMPLEH2C00002"))
        let one = book.standalone(printer, now: 150, controls: false, usage: true, result: nil, owner: a)
        _ = book.observe(printer, one, 150)
        let request = try #require(book.local?.request)
        let ticket = try #require(request.ticket)
        #expect(ticket.printer == a.id)
        let result = UsageResult(request: request, grams: ["0:0": 35], total: 35, at: 151)
        for change in ["printer","generation","request","none"] {
            var other = request
            if change == "printer" { other.ticket = .init(printer:b.id,generation:a.generation,requestID:ticket.requestID) }
            if change == "generation" { other.ticket = .init(printer:a.id,generation:b.generation,requestID:ticket.requestID) }
            if change == "request" { other.ticket = .init(printer:a.id,generation:a.generation) }
            if change == "none" { other.ticket = nil }
            #expect(!result.matches(other, now: 152))
        }
        try JSONEncoder().encode(book).write(to: root.appendingPathComponent("filament.json"))
        let store = try FilamentStore(directory: root, standalone:true, controls:false, usage:true)
        try await store.bind(to:a)
        _ = try await store.observe(printer, at:instant)
        let disk = try JSONDecoder().decode(UsageRequest.self, from: Data(contentsOf:root.appendingPathComponent("request.json")))
        #expect(disk == request)
        await #expect(throws: Installation.Failure.self) { try await store.bind(to:b) }
    }

    @Test func singleWriterLease() throws {
        let root = try temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try WriterLease(root)
        _ = withExtendedLifetime(first) {
            #expect(throws: Installation.Failure.self) { _ = try WriterLease(root) }
        }
    }
}

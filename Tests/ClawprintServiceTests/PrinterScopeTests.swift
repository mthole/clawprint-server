import BambuKit
import Foundation
import Hummingbird
import HummingbirdTesting
import Testing
@testable import ClawprintService

struct PrinterScopeTests {
    struct State: Decodable {
        let id: String
        let target: String
        let writable: Bool
        let status: ClawprintAPI.Status
    }
    struct Directory: Decodable {
        struct Item: Decodable { let id: String; let label: String; let writable: Bool }
        let printers: [Item]
    }

    @Test func setupShowsOnlyThisClientsPublicOperatorIDEvenWithNoPrinters() async throws {
        let code = "synthetic browser or phone session"
        let suffix = String(Pairing.digest(code).prefix(12))
        for (role, expected) in [("device", suffix), ("editor", "editor-" + suffix), ("web", "web-" + suffix),
                                ("proxy", nil), ("camera", nil), ("ha", nil)] {
            let principal = PrinterPrincipal(kind: role, credential: code, canEdit: true)
            let list = await PrinterList([], for: principal, instance: "example")
            let body = try JSONEncoder().encode(list)
            let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            #expect(json["setupClient"] as? String == expected)
            #expect(!String(decoding: body, as: UTF8.self).contains(code))
            #expect(!String(decoding: body, as: UTF8.self).contains(Pairing.digest(code)))
            let home = await PrinterList([], for: principal, instance: "example", home: true)
            #expect(!String(decoding: try JSONEncoder().encode(home), as: UTF8.self).contains("setupClient"))
        }
    }

    @Test func theFirstPrinterIsPermanentAndGrantsDoNotFollowNames() async throws {
        let a = APITests.Sent(), b = APITests.Sent()
        var (original, root) = try APITests().make(a)
        var (other, dir) = try APITests().make(b)
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: dir)
        }
        let aa = PrinterRecord(serialDigest: PrinterRecord.digest("EXAMPLEH2C00001"))
        let bb = PrinterRecord(serialDigest: PrinterRecord.digest("EXAMPLEH2C00002"),
                               name: "Bambu Lab", host: "fixture-b", serial: "EXAMPLEH2C00002")
        let file = root.appendingPathComponent("printers.json")
        let key = PrinterPrincipal(kind: "proxy", credential: original.apiToken, canEdit: true).key
        @Sendable func authorize(_ grant: PrinterRecord.Grant?, enabled: Bool = true) throws {
            var change = bb
            change.grants[key] = grant
            var primary = aa
            primary.enabled = enabled
            let manifest = PrinterManifest(legacyPrinterID: aa.id, printers: [change, primary])
            try JSONEncoder().encode(manifest).write(to: file, options: .atomic)
        }
        try authorize(nil)
        original.scope = PrinterScope(root: root, record: aa, legacy: true)
        other.scope = PrinterScope(root: root, record: bb, legacy: false)
        await original.monitor.receive(EditorTests().running, at: .now)
        await other.monitor.receive(EditorTests().running, at: .now)
        let auth = APITests().auth
        let base = "/v2/printers/"
        let first = base + aa.id, second = base + bb.id
        let pause = try ClawprintAPI.encoder.encode(PrinterCommand.pause)
        let app = Application(router: original.router(companions: [other]))
        try await app.test(.router) { client in
            try await client.execute(uri: "/v2/printers", method: .get, headers: auth) {
                #expect($0.status == .ok)
                let list = try JSONDecoder().decode(Directory.self, from: Data($0.body.readableBytesView))
                #expect(list.printers.map(\.id) == [aa.id])
                #expect(list.printers.first?.label == "Bambu Lab")
            }
            for uri in [second + "/state", second + "/events", second + "/camera/frame.jpeg",
                        base + UUID().uuidString + "/state"] {
                try await client.execute(uri: uri, method: .get, headers: auth) { #expect($0.status == .notFound) }
            }
            try authorize(.init(edit: false))
            try await client.execute(uri: second + "/state", method: .get, headers: auth) {
                let read = try ClawprintAPI.decoder.decode(State.self, from: Data($0.body.readableBytesView))
                #expect(!read.writable)
                #expect(read.status.serverFeatures?.contains("controls") == false)
                #expect(read.status.cameraPath == second + "/camera/stream.m3u8")
            }
            try await client.execute(uri: second + "/commands", method: .post, headers: auth, body: ByteBuffer(bytes: pause)) {
                #expect($0.status == .forbidden)
            }
            try authorize(.init(edit: true))
            try await client.execute(uri: "/v2/printers", method: .get, headers: auth) {
                let list = try JSONDecoder().decode(Directory.self, from: Data($0.body.readableBytesView))
                #expect(list.printers.count == 2)
                #expect(Set(list.printers.map(\.label)).count == 2)
                #expect(!String(buffer: $0.body).contains("fixture-b"))
                #expect(!String(buffer: $0.body).contains("EXAMPLE"))
            }
            let target = try await client.execute(uri: second + "/state", method: .get, headers: auth) {
                let state = try ClawprintAPI.decoder.decode(State.self, from: Data($0.body.readableBytesView))
                #expect(state.writable && state.id == bb.id)
                return state.target
            }
            var scoped = auth
            scoped[.init("X-Clawprint-Target")!] = target
            for uri in [first + "/commands", "/v1/commands"] {
                try await client.execute(uri: uri, method: .post, headers: scoped, body: ByteBuffer(bytes: pause)) {
                    #expect($0.status == .conflict)
                }
            }
            try await client.execute(uri: second + "/commands", method: .post, headers: scoped, body: ByteBuffer(bytes: pause)) {
                #expect($0.status == .accepted)
            }
            try await client.execute(uri: second + "/commands", method: .post, headers: scoped, body: ByteBuffer(bytes: pause)) {
                #expect($0.status == .conflict)
            }
            #expect(a.commands.isEmpty && b.commands == [.pause])
            try authorize(nil)
            try await client.execute(uri: second + "/state", method: .get, headers: auth) { #expect($0.status == .notFound) }
            try authorize(.init(edit: true), enabled: false)
            try await client.execute(uri: "/v1/state", method: .get, headers: auth) { #expect($0.status == .notFound) }
            try await client.execute(uri: second + "/state", method: .get, headers: auth) { #expect($0.status == .ok) }
        }
    }

    @Test func disconnectCanRevokeItsOwnGrantWithoutInvalidatingTheResponse() async throws {
        var (api, root) = try APITests().make(.init())
        defer { try? FileManager.default.removeItem(at: root) }
        let record = PrinterRecord(serialDigest: PrinterRecord.digest("EXAMPLEH2C00001"))
        let manifest = PrinterManifest(legacyPrinterID: record.id, printers: [record])
        try JSONEncoder().encode(manifest).write(to: root.appendingPathComponent("printers.json"))
        let pairing = try Pairing(directory: root)
        let token = Pairing.digest(UUID().uuidString)
        try Data().write(to: root.appendingPathComponent("pairing/device-" + Pairing.digest(token)))
        api.scope = PrinterScope(root: root, record: record, legacy: true)
        api.pairing = pairing
        let headers: HTTPFields = [.authorization: "Bearer \(token)"]
        try await Application(router: api.router()).test(.router) { client in
            try await client.execute(uri: "/v1/pairing", method: .delete, headers: headers) {
                #expect($0.status == .noContent)
            }
            try await client.execute(uri: "/v2/printers", method: .get, headers: headers) {
                #expect($0.status == .unauthorized)
            }
        }
    }

    @Test func pendingDispatchExpiresOnNewJobOrDisconnectButNotProgress() async throws {
        for disconnect in [true, false] {
            let monitor = Monitor()
            await monitor.receive(EditorTests().running, at: .now)
            let version = await monitor.report.version
            let reserved = try await monitor.checkVersion(version, reserve: true)
            let check = PrinterAuthorization(version: version, lease: reserved)
            await monitor.receive(Data(#"{"print":{"command":"push_status","msg":1,"mc_percent":47}}"#.utf8), at: .now)
            #expect(check.current())
            if disconnect {
                await monitor.disconnected()
                await monitor.receive(EditorTests().running, at: .now)
            } else {
                await monitor.receive(Data(#"{"print":{"command":"push_status","msg":1,"task_id":"12"}}"#.utf8), at: .now)
            }
            #expect(!check.current())
        }
    }

    @Test func disconnectRequiresACompleteNewReportAndResetsConfirmations() async {
        let monitor = Monitor()
        await monitor.receive(EditorTests().running, at: .now)
        let initial = await monitor.report
        await monitor.disconnected()
        await monitor.receive(Data(#"{"print":{"command":"push_status","msg":1,"mc_percent":45}}"#.utf8), at: .now)
        await monitor.receive(Data(#"{"print":{"command":"push_status","msg":1,"gcode_state":"RUNNING"}}"#.utf8), at: .now)
        #expect(await monitor.snapshot?.taskID == initial.printer?.taskID)
        #expect(await !monitor.report.recent(at: .now, within: 120))
        await monitor.receive(EditorTests().running, at: .now)
        #expect(await monitor.ready)
        #expect(await monitor.report.version != initial.version)
        let topic = "device/EXAMPLEH2C00002/report"
        #expect(!PrinterConnection.accepts(topic: topic, payload: EditorTests().running, serial: "EXAMPLEH2C00001"))
        let wrong = Data(#"{"print":{"sn":"EXAMPLEH2C00001","gcode_state":"RUNNING"}}"#.utf8)
        #expect(!PrinterConnection.accepts(topic: topic, payload: wrong, serial: "EXAMPLEH2C00002"))
        #expect(PrinterConnection.accepts(topic: topic, payload: EditorTests().running, serial: "EXAMPLEH2C00002"))
    }
}

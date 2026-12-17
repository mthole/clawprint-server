import BambuKit
import Foundation
import HummingbirdTesting
import Hummingbird
import Testing
@testable import ClawprintService

@Suite struct APITests {
    final class Sent: @unchecked Sendable {
        var commands: [PrinterCommand] = []
        var connected = true
    }

    let token = String(repeating: "ab", count: 20)

    func make(_ sent: Sent) throws -> (HTTPAPI, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let api = HTTPAPI(apiToken: token, monitor: Monitor(), store: try DeviceStore(directory: dir), camera: nil,
                          eventLog: try EventLog(directory: dir)) { command in
            guard sent.connected else { throw PrinterConnection.NotConnected() }
            sent.commands.append(command)
        }
        return (api, dir)
    }

    var auth: HTTPFields { [.authorization: "Bearer \(token)"] }

    @Test func needsTheToken() async throws {
        let (api, dir) = try make(Sent())
        defer { try? FileManager.default.removeItem(at: dir) }
        try await Application(router: api.router()).test(.router) { client in
            try await client.execute(uri: "/v1/state", method: .get) { #expect($0.status == .unauthorized) }
            try await client.execute(uri: "/v1/state", method: .get, headers: [.authorization: "Bearer wrong"]) { #expect($0.status == .unauthorized) }
            try await client.execute(uri: "/health", method: .get) { #expect($0.status == .ok) }
            try await client.execute(uri: "/camera/nope/stream.m3u8", method: .get) { #expect($0.status == .notFound) } // no camera configured
        }
    }

    @Test func stateBeforeAnyReport() async throws {
        let (api, dir) = try make(Sent())
        defer { try? FileManager.default.removeItem(at: dir) }
        try await Application(router: api.router()).test(.router) { client in
            try await client.execute(uri: "/v1/state", method: .get, headers: auth) { response in
                #expect(response.status == .ok)
                let status = try ClawprintAPI.decoder.decode(ClawprintAPI.Status.self, from: Data(response.body.readableBytesView))
                #expect(status.printer == nil)
                #expect(!status.online)
                #expect(status.cameraPath == "/camera/\(api.cameraKey)/stream.m3u8")
            }
        }
    }

    @Test func recoveryChannelIsOptInAndSurvivesARestart() async throws {
        let (api, dir) = try make(Sent())
        defer { try? FileManager.default.removeItem(at: dir) }
        let data = Data(#"{"print":{"command":"push_status","gcode_state":"RUNNING","subtask_name":"Box","task_id":"44"}}"#.utf8)
        await api.monitor.receive(data, at: .now)
        let snap = try #require(await api.monitor.snapshot)
        var planner = ActivityPlanner()
        let start = PrinterEvent(kind: .started, at: .now, jobName: "Box", taskID: "44")
        _ = planner.handle(start, snapshot: snap, now: .now)
        try await api.store.setPlanner(planner)
        try await api.store.setChannel("demo", for: .sandbox)
        let restored = try DeviceStore(directory: dir)
        let state = await restored.state
        #expect(state.channel(for: snap, environment: .sandbox) == "demo")
        try await Application(router: api.router()).test(.router) { client in
            for env in [nil, "sandbox", "production"] as [String?] {
                var headers = auth
                headers[.init("X-Clawprint-APNs")!] = env
                try await client.execute(uri: "/v1/state", method: .get, headers: headers) { response in
                    let status = try ClawprintAPI.decoder.decode(ClawprintAPI.Status.self, from: Data(response.body.readableBytesView))
                    #expect(status.activityChannel == (env == "sandbox" ? "demo" : nil))
                }
            }
        }
    }

    @Test func commands() async throws {
        let sent = Sent()
        let (api, dir) = try make(sent)
        defer { try? FileManager.default.removeItem(at: dir) }
        try await Application(router: api.router()).test(.router) { client in
            let pause = try ClawprintAPI.encoder.encode(PrinterCommand.pause)
            try await client.execute(uri: "/v1/commands", method: .post, headers: auth, body: ByteBuffer(bytes: pause)) {
                #expect($0.status == .conflict) // no print to pause
            }
            let light = try ClawprintAPI.encoder.encode(PrinterCommand.chamberLight(on: true))
            try await client.execute(uri: "/v1/commands", method: .post, headers: auth, body: ByteBuffer(bytes: light)) {
                #expect($0.status == .accepted)
            }
            let tooHot = try ClawprintAPI.encoder.encode(PrinterCommand.startDrying(ams: 0, temperature: 90, hours: 2))
            try await client.execute(uri: "/v1/commands", method: .post, headers: auth, body: ByteBuffer(bytes: tooHot)) {
                #expect($0.status == .badRequest)
            }
            try await client.execute(uri: "/v1/commands", method: .post, headers: auth, body: ByteBuffer(string: "{\"explode\":{}}")) {
                #expect($0.status == .badRequest)
            }
            sent.connected = false
            try await client.execute(uri: "/v1/commands", method: .post, headers: auth, body: ByteBuffer(bytes: light)) {
                #expect($0.status == .serviceUnavailable)
            }
        }
        #expect(sent.commands == [.chamberLight(on: true)])
    }

    @Test func deviceRegistration() async throws {
        let (api, dir) = try make(Sent())
        defer { try? FileManager.default.removeItem(at: dir) }
        let phone = String(repeating: "c", count: 64)
        try await Application(router: api.router()).test(.router) { client in
            let r = try ClawprintAPI.encoder.encode(ClawprintAPI.DeviceRegistration(token: phone, environment: "sandbox", name: "iPhone", pushToStartToken: "ab12"))
            try await client.execute(uri: "/v1/devices", method: .post, headers: auth, body: ByteBuffer(bytes: r)) { #expect($0.status == .ok) }
            let bad = try ClawprintAPI.encoder.encode(ClawprintAPI.DeviceRegistration(token: "x", environment: "moon"))
            try await client.execute(uri: "/v1/devices", method: .post, headers: auth, body: ByteBuffer(bytes: bad)) { #expect($0.status == .badRequest) }
        }
        #expect(await api.store.devices.map(\.name) == ["iPhone"])
        try await Application(router: api.router()).test(.router) { client in
            try await client.execute(uri: "/v1/devices/\(phone)", method: .delete, headers: auth) { #expect($0.status == .noContent) }
        }
        #expect(await api.store.devices.isEmpty)
    }

    @Test func commandsFitThePrinterAndTheAlert() throws {
        var state = PrinterState()
        state.apply(try printingFixture())
        var s = state.snapshot
        s.gcodeState = .running
        s.taskID = "B"
        #expect(HTTPAPI.refusal(for: .pause, printer: s, alertTask: nil) == nil)
        #expect(HTTPAPI.refusal(for: .stop, printer: s, alertTask: "B") == nil)
        #expect(HTTPAPI.refusal(for: .stop, printer: s, alertTask: "A") != nil) // an old alert
        #expect(HTTPAPI.refusal(for: .resume, printer: s, alertTask: nil) != nil)
        s.taskID = nil // task_id "0" mid-print: not a different print
        #expect(HTTPAPI.refusal(for: .pause, printer: s, alertTask: "B") == nil)
        s.gcodeState = .finish
        #expect(HTTPAPI.refusal(for: .stop, printer: s, alertTask: nil) != nil)
        #expect(HTTPAPI.refusal(for: .stop, printer: nil, alertTask: nil) != nil)
        #expect(HTTPAPI.refusal(for: .chamberLight(on: false), printer: nil, alertTask: nil) == nil)
    }

    @Test func cameraRelayOnlyServesTheStream() {
        #expect(HTTPAPI.cameraUpstream("stream.m3u8", query: "src=config", stream: "printer")! == ("api/stream.m3u8", "?src=printer"))
        #expect(HTTPAPI.cameraUpstream("hls/segment.m4s", query: "id=Ab12&n=3", stream: "printer")! == ("api/hls/segment.m4s", "?id=Ab12&n=3"))
        #expect(HTTPAPI.cameraUpstream("hls/../config", query: nil, stream: "printer") == nil)
        #expect(HTTPAPI.cameraUpstream("hls/playlist.m3u8", query: "id=x/../../api/config", stream: "printer") == nil)
        #expect(HTTPAPI.cameraUpstream("hls/playlist.m3u8", query: "id=x%2F", stream: "printer") == nil)
        #expect(HTTPAPI.cameraUpstream("api/config", query: nil, stream: "printer") == nil)
    }

    @Test func snapshotIDsCantEscape() {
        #expect(Camera.isSafeID("0f3a-77"))
        #expect(!Camera.isSafeID("../state.json"))
        #expect(!Camera.isSafeID(""))
        #expect(!Camera.isSafeID("ＦＦ")) // fullwidth letters pass isHexDigit
    }
}

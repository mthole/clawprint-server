import Foundation
import Testing
import Hummingbird
import HummingbirdTesting
@testable import ClawprintService

struct ViewerTests {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var folder: URL { dir.appendingPathComponent("viewers") }
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let code = "ABCD2345EFGH"

    func invite(_ expiry: Int) throws {
        try Data(String(expiry).utf8).write(to: folder.appendingPathComponent("invite-" + Pairing.digest(code)))
    }

    @Test func webIsSingleUseAndSeparateFromPhonesAndCameras() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let view = try Viewers(directory: dir)
        let phones = try Pairing(directory: dir)
        try invite(1_800_000_000)
        #expect(try await view.redeem(code, at: now) == nil)
        try invite(1_800_000_400)
        #expect(try await view.redeem(code, at: now) == nil)
        try invite(1_800_000_300)
        #expect(try await view.redeem("wrong", at: now) == nil)
        let token = try #require(try await view.redeem("abcd-2345-efgh", at: now))
        #expect(try await view.redeem(code, at: now) == nil)
        #expect(await !phones.allows(token))
        #expect(await !phones.allowsCamera(String(Pairing.digest("clawprint-camera:" + token).prefix(32))))
        #expect(await !view.allowsCamera("Bearer " + token))
        #expect(await !view.allowsWeb(code, at: now))
        #expect(await view.allowsWeb(token, at: now))
        #expect(await !view.allowsWeb(token, at: now.addingTimeInterval(30*86400)))
        let restarted = try Viewers(directory: dir)
        #expect(await restarted.allowsWeb(token, at: now))
        try await restarted.signOut(token)
        #expect(await !view.allowsWeb(token, at: now))
    }

    @Test func cameraCredentialCannotOpenDashboardOrApp() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let viewers = try Viewers(directory: dir)
        let phones = try Pairing(directory: dir)
        let password = String(repeating: "ac", count: 32)
        let file = folder.appendingPathComponent("camera-hall")
        try Data(Pairing.digest(password).utf8).write(to: file)
        func basic(_ name: String, _ pass: String) -> String {
            "Basic " + Data("\(name):\(pass)".utf8).base64EncodedString()
        }
        #expect(await viewers.allowsCamera(basic("hall",password)))
        #expect(await !viewers.allowsCamera(basic("hall",password + "x")))
        #expect(await !viewers.allowsCamera(basic("other",password)))
        #expect(await !viewers.allowsCamera("Basic ?"))
        #expect(await !viewers.allowsWeb(password))
        #expect(await !phones.allows(password))
        try FileManager.default.removeItem(at: file)
        #expect(await !viewers.allowsCamera(basic("hall",password)))
    }

    @Test func viewerEndpointsAndRedaction() async throws {
        let sent = APITests.Sent()
        var (api, root) = try APITests().make(sent)
        defer { try? FileManager.default.removeItem(at: dir); try? FileManager.default.removeItem(at: root) }
        let viewers = try Viewers(directory: dir)
        api.viewers = viewers
        api.pairing = try Pairing(directory: root)
        api.relay = try NotificationRelay(directory: root)
        try invite(Int(Date.now.timeIntervalSince1970) + 298)
        let session = try #require(try await viewers.redeem(code))
        let cookie: HTTPFields = [.cookie: "__Host-clawprint=" + session]
        _ = await api.monitor.receive(Data(#"{"print":{"command":"push_status","gcode_state":"RUNNING","mc_percent":61,"subtask_name":"Pilot&amp;apos;s Planter","task_id":"private-id","gcode_file":"private.3mf","ipcam":{"rtsp_url":"rtsps://private"}}}"#.utf8), at: .now)
        try await Application(router: api.router()).test(.router) { client in
            for path in ["/watch/status","/watch/camera/stream.m3u8","/live/frame.jpeg","/live/stream.m3u8","/live/stream.ts"] {
                try await client.execute(uri: path, method: .get) { #expect($0.status == .unauthorized) }
            }
            try await client.execute(uri: "/watch/status", method: .get, headers: cookie) {
                #expect($0.status == .ok)
                let data = String(buffer: $0.body)
                #expect(data.contains("Pilot's Planter") && !data.contains("&amp;"))
                #expect(data.contains("61"))
                for field in ["private","cameraPath","taskID","jobFile","activityChannel","device","history","rtsp","apiToken"] {
                    #expect(!data.contains(field))
                }
            }
            for path in ["/v1/commands", "/v1/filament","/v1/relay/test"] {
                try await client.execute(uri: path, method: .post, headers: cookie) { #expect($0.status == .unauthorized) }
            }
            try await client.execute(uri: "/v1/state", method: .get, headers: cookie) { #expect($0.status == .unauthorized) }
            try await client.execute(uri: "/live/frame.jpeg", method: .get, headers: cookie) { #expect($0.status == .unauthorized) }
            try await client.execute(uri: "/watch/login", method: .post, headers: [.origin: "https://other.invalid"]) { #expect($0.status == .forbidden) }
            try await client.execute(uri: "/watch/logout", method: .post, headers: cookie) { #expect($0.status == .forbidden) }
            #expect(sent.commands.isEmpty)
        }
    }
}

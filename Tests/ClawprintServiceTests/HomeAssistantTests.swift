import BambuKit
import Foundation
import Testing
import Hummingbird
import HummingbirdTesting
@testable import ClawprintService

struct HomeAssistantTests {
    @Test func narrowReaderNeverSeesJobsOrControls() async throws {
        let sent = APITests.Sent()
        var (api,root) = try APITests().make(sent)
        defer { try? FileManager.default.removeItem(at:root) }
        let views = try Viewers(directory:root)
        api.viewers = views
        let name = "tester"
        let secret = String(repeating:"10",count:32)
        let auth = "Bearer ha." + name + "." + secret
        let credential = root.appendingPathComponent("viewers/ha-" + name)
        try Data(Pairing.digest(secret).utf8).write(to:credential)
        let headers: HTTPFields = [.authorization:auth]
        try Data(Pairing.digest(secret).utf8).write(to:root.appendingPathComponent("viewers/camera-camera"))
        let basic = "Basic " + Data(("camera:" + secret).utf8).base64EncodedString()
        _ = await api.monitor.receive(Data(#"{"print":{"command":"push_status","gcode_state":"RUNNING","mc_percent":61,"task_id":"private-id","subtask_name":"private-model","ams":{"tray_exist_bits":"10000","ams":[{"id":"128","humidity_raw":29,"dry_time":754,"tray":[{"id":0,"tray_color":"112233FF","tray_type":"PETG","remain":64}]}]}}}"#.utf8),at:.now)
        try await api.eventLog.append(.init(kind:.resumed,at:.now,jobName:"private"))
        try await api.eventLog.append(.init(kind:.filamentShortage,at:.now,jobName:"private",detail:"private"))
        try await api.eventLog.append(.init(kind:.paused,at:.now,jobName:"private",code:"runout"))
        try await Application(router:api.router()).test(.router) { c in
            for invalid in [basic, "", "Bearer "+secret, "Bearer ha.../"+secret, auth+"a"] {
                try await c.execute(uri:"/ha/status",method:.get,headers:[.authorization:invalid]) {
                    #expect($0.status == .unauthorized)
                }
            }
            try await c.execute(uri:"/ha/status",method:.get,headers:headers) {
                #expect($0.status == .ok)
                let body = String(buffer:$0.body)
                for expected in ["resumed","filamentShortage","filamentRunout","112233FF","754","128:0","64"] {
                    #expect(body.contains(expected))
                }
                for forbidden in ["private","Bearer","jobName","taskID","activityChannel","accessCode","cameraPath","uuid","rolls","stored"] {
                    #expect(!body.contains(forbidden))
                }
            }
            for path in ["/watch/status","/v1/state","/v1/events"] {
                try await c.execute(uri:path,method:.get,headers:headers) { #expect($0.status == .unauthorized) }
            }
            for path in ["/v1/commands","/v1/filament"] {
                try await c.execute(uri:path,method:.post,headers:headers) { #expect($0.status == .unauthorized) }
            }
            try await c.execute(uri:"/live/frame.jpeg",method:.get,headers:headers) { #expect($0.status == .notFound) }
            try FileManager.default.removeItem(at:credential)
            for path in ["/ha/status","/live/frame.jpeg","/live/stream.ts"] {
                try await c.execute(uri:path,method:.get,headers:headers) { #expect($0.status == .unauthorized) }
            }
            #expect(sent.commands.isEmpty)
        }
        #expect(try Viewers(directory:root).instanceID == views.instanceID)
    }
}

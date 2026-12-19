import BambuKit
import Foundation
import Hummingbird
import HummingbirdTesting
import Testing
@testable import ClawprintService

struct EditorTests {
    let now = Date(timeIntervalSince1970:1_800_000_000)
    func editor(_ root: URL, at stamp: Date) async throws -> (Viewers, String) {
        let v = try Viewers(directory:root)
        let invite = "ABCD2345EFGH"
        let url = root.appendingPathComponent("viewers/edit-invite-" + Pairing.digest(invite))
        try Data(String(Int(stamp.timeIntervalSince1970)+300).utf8).write(to:url)
        #expect(try await v.redeem(invite,at:stamp) == nil)
        let token = try #require(try await v.redeem(invite,role:.editor,at:stamp))
        #expect(try await v.redeem(invite,role:.editor,at:stamp) == nil)
        #expect(await v.role(token,at:stamp) == .editor)
        #expect(await v.role(token,at:stamp+Double(Viewers.lifetime)) == nil)
        return (v,token)
    }

    func action(_ operation: String, _ stamp: UUID, _ extra: String = "") throws -> EditorAction {
        try JSONDecoder().decode(EditorAction.self,from:Data("""
            {"operation":"\(operation)","version":"\(stamp)"\(extra)}
            """.utf8))
    }

    let running = Data(#"{"print":{"command":"push_status","msg":0,"task_id":"11","subtask_name":"Box","gcode_state":"RUNNING","lights_report":[{"node":"chamber_light","mode":"off"}],"ams":{"tray_exist_bits":"1","ams":[{"id":0,"dry_setting":{"dry_temperature":45,"dry_duration":8},"tray":[{"id":0,"tray_type":"PLA","tray_color":"001122FF","remain":-1,"tag_uid":"0000000000000000","tray_uuid":"00000000000000000000000000000000"}]}]}}}"#.utf8)

    @Test func previewIsScopedAndOneTimeAndChecksFreshness() async throws {
        let sent = APITests.Sent()
        var (api,root) = try APITests().make(sent)
        defer { try? FileManager.default.removeItem(at:root) }
        let (v,token) = try await editor(root,at:now)
        let (other,second) = try await editor(root,at:now)
        #expect(await other.role(token,at:now) == .editor)
        await api.monitor.receive(running,at:.now)
        let version = await api.monitor.report.version
        let pause = try action("pause",version)
        let plan = try await pause.plan(api)
        let ticket = try await v.preview(token,action:pause,prompt:plan.prompt,at:now)
        await #expect(throws:InventoryConflict.self) { try await v.take(second,id:ticket.id,at:now) }
        await #expect(throws:InventoryConflict.self) { try await v.take(token,id:ticket.id,at:now+46) }
        let one = try await v.preview(token,action:pause,prompt:plan.prompt,at:now+47)
        _ = try await v.take(token,id:one.id,at:now+48)
        await #expect(throws:InventoryConflict.self) { try await v.take(token,id:one.id,at:now+48) }
        #expect(sent.commands.isEmpty)
        api.commandsEnabled = false
        await #expect(throws:InventoryConflict.self) { try await pause.plan(api) }
        api.commandsEnabled = true
        await api.monitor.receive(Data(#"{"print":{"command":"push_status","msg":1,"task_id":"12"}}"#.utf8),at:.now)
        await #expect(throws:InventoryConflict.self) { try await api.applyEditor(pause,checked:plan.prompt) }
        #expect(sent.commands.isEmpty)
        let valid = try action("pause",await api.monitor.report.version)
        let ok = try await valid.plan(api)
        #expect(try await api.applyEditor(valid,checked:ok.prompt))
        await #expect(throws:InventoryConflict.self) { try await api.applyEditor(valid,checked:ok.prompt) }
        #expect(sent.commands == [.pause])
        let stop = try action("stop",await api.monitor.report.version)
        #expect(try await stop.plan(api).prompt.destructive)
        try await other.signOut(token)
        #expect(await v.role(token,at:now) == nil)
    }

    @Test func controlledDryingAndManualRollValidation() async throws {
        let sent = APITests.Sent()
        var (api,root) = try APITests().make(sent)
        defer { try? FileManager.default.removeItem(at:root) }
        let store = try FilamentStore(directory:root,standalone:true,controls:true,usage:true)
        api.filament = store
        await api.monitor.receive(running,at:.now)
        let p = try #require(await api.monitor.snapshot)
        _ = try await store.observe(p)
        let v = await api.monitor.report.version
        let hot = try action("startDrying",v,#","unit":0,"temperature":85,"hours":8"#)
        let missing = try action("startDrying",v,#","unit":128,"temperature":65,"hours":4"#)
        let cool = try action("startDrying",v,#","unit":0,"temperature":45,"hours":8"#)
        await #expect(throws:InventoryConflict.self) { try await hot.plan(api) }
        await #expect(throws:InventoryConflict.self) { try await missing.plan(api) }
        #expect(try await cool.plan(api).prompt.title.contains("45"))
        let inv = await store.view
        let settings = ",\"unit\":0,\"slot\":1,\"revision\":\(inv.revision),\"capacity\":1000,\"name\":\"Blue\",\"grams\":350"
        let save = try action("save",v,settings)
        let plan = try await save.plan(api)
        #expect(try await !api.applyEditor(save,checked:plan.prompt))
        #expect(await store.view.rolls["0:0"]?.grams == 350)
        await #expect(throws:InventoryConflict.self) { try await api.applyEditor(save,checked:plan.prompt) }
        #expect(sent.commands.isEmpty)
        #expect(throws:DecodingError.self) { try action("pushAll",v) }
        #expect(throws:DecodingError.self) { try action("drying",v) }
    }

    @Test func unnamedReportsStayIdentifiableAndNeverBuryInstructions() throws {
        let known = HMSEntry(attr: 0x0500_0600, code: 0x0002_0004)
        let blank = HMSEntry(attr: 0x0500_0600, code: 0x0002_0005)
        var p = PrinterSnapshot(report: ["gcode_state":"PAUSE"])
        var current = CurrentAlerts()
        p.hms = [blank, blank, known]
        current.observe(p, now: now, reset: false)
        #expect(current.list.map(\.code) == [known.id, blank.id])
        let item = try #require(current.list.last)
        #expect(item.source == "Mainboard" && item.level == .error && item.message.contains(blank.id))
        p.hms.reverse()
        current.observe(p, now: now + 1, reset: false)
        #expect(current.list.last?.id == item.id)
        p.hms.removeAll()
        current.observe(p, now: now + 2, reset: false)
        #expect(current.list.isEmpty)
    }

    @Test func diagnosticsEscalateEvenIfDismissedBeforeAPause() throws {
        var p = PrinterSnapshot(report: ["gcode_state":"RUNNING"])
        let codes = ["0500_0600_0002_0006","0500_0600_0002_0005","0500_0200_0003_000A"]
        p.hms = codes.compactMap { HMSEntry(id: $0) }
        var current = CurrentAlerts()
        current.observe(p, now: now, reset: false)
        #expect(Set(current.list.map(\.code)) == Set(codes))
        #expect(current.list.allSatisfy { $0.level == .info })
        let first = try #require(current.list.first)
        try current.set(.init(id: first.id, dismissed: true))
        p.gcodeState = .pause
        current.observe(p, now: now + 1, reset: false)
        #expect(current.list.map(\.level) == [.error, .error, .warning])
        #expect(current.list.allSatisfy { !$0.dismissed && $0.id != first.id })
        p.hms.append(.init(attr:0x1234_1234,code:0x0001_9999))
        p.hms.append(.init(attr:0x0700_7000,code:0x0002_0008))
        current.observe(p, now: now + 2, reset: false)
        #expect(current.list.first?.code == "1234_1234_0001_9999")
        #expect(current.list[1].code == "0700_7000_0002_0008")
        p.hms.removeLast(2)
        p.gcodeState = .finish
        current.observe(p, now: now + 3, reset: true)
        #expect(current.list.allSatisfy { $0.level == .info })
    }

    @Test func dismissTracksOnlyOneOccurrenceAndPreservesFault() async throws {
        let monitor = Monitor()
        let fault = Data(#"{"print":{"command":"push_status","msg":0,"gcode_state":"RUNNING","hms":[{"attr":402691840,"code":196609},{"attr":402691840,"code":196609}],"print_error":402685969}}"#.utf8)
        await monitor.receive(fault,at:now)
        let alerts = await monitor.report.alerts
        #expect(alerts.count == 2)
        let warning = try #require(alerts.first(where: { $0.code == "1800_9700_0003_0001" }))
        let dismiss = ClawprintAPI.AlertChange(id:warning.id,dismissed:true)
        try await monitor.setAlert(dismiss,at:now+2)
        await monitor.receive(fault,at:now+3)
        #expect(await monitor.report.alerts.filter(\.dismissed).map(\.id) == [warning.id])
        #expect(await monitor.snapshot?.hms.isEmpty == false)
        try await monitor.setAlert(.init(id:warning.id,dismissed:false),at:now+4)
        #expect(await monitor.report.alerts.allSatisfy { !$0.dismissed })
        try await monitor.setAlert(dismiss,at:now+5)
        await monitor.receive(Data(#"{"print":{"command":"push_status","msg":1,"hms":[],"print_error":0}}"#.utf8),at:now+6)
        #expect(await monitor.report.alerts.isEmpty)
        await monitor.receive(fault,at:now+7)
        await #expect(throws:InventoryConflict.self) { try await monitor.setAlert(dismiss,at:now+8) }
        let next = try #require(await monitor.report.alerts.first)
        await #expect(throws:InventoryConflict.self) { try await monitor.setAlert(.init(id:next.id,dismissed:true),at:now+40) }
        #expect(await monitor.report.alerts.allSatisfy { !$0.dismissed })
    }
}

import BambuKit
import Foundation
import Testing
@testable import ClawprintService

struct FilamentTests {
    func fixture() throws -> (PrinterSnapshot, FilamentSource, FilamentBook) {
        var p = try PushTests().snapshot(.running)
        p.taskID = "run1"
        p.jobName = "Sample"
        let tray = #"{"id":0,"type":"PLA","color":"AABBCCFF","occupied":true}"#
        let others = (1...3).map { "{\"id\":\($0),\"occupied\":false}" }.joined(separator:",")
        let unit = "{\"id\":0,\"humidityPercent\":23,\"supportsDrying\":true,\"trays\":[\(tray),\(others)]}"
        p.ams = [try JSONDecoder().decode(AMSUnit.self, from: Data(unit.utf8))]
        let source = FilamentSource(at:100, start:90, job:"Sample", phase:"running", grams:["0:0":25],
            weightAt:95, trays:["0:0":.init(type:"PLA", color:"AABBCCFF", temperature:55, hours:8)],
            trackingFree:true, dryingFree:true, total:25)
        var book = FilamentBook()
        book.ui.rolls["0:0"] = .init(name:"Blue", type:"PLA", color:"AABBCCFF", capacity:1000, grams:400)
        book.ui.trackingOwned = true
        book.ui.dryingOwned = true
        book.ui.autoDry = true
        book.ui.units = [0]
        return (p,source,book)
    }

    @Test func pickupClearsOnlyMatchingFinishedPresentation() throws {
        var (p,s,_) = try fixture()
        s.pickedUp = true
        s.phase = "finish"
        #expect(!s.collected(p,at:100))
        p.gcodeState = .finish
        #expect(s.collected(p,at:100))
        #expect(!s.collected(p,at:180))
        var status = ClawprintAPI.Status(printer:p,online:true,lastReportAt:nil,cameraPath:"",framePath:"")
        #expect(status.displayPrinter?.gcodeState == .finish)
        status.pickedUp = true
        #expect(status.displayPrinter?.gcodeState == .idle)
        #expect(status.displayPrinter?.jobName == nil)
        #expect(status.printer?.gcodeState == .finish)
        s.job = "Other job"
        #expect(!s.collected(p,at:100))
        status.printer?.gcodeState = .failed
        #expect(status.displayPrinter?.gcodeState == .failed)
    }

    @Test func onceEvenAfterRestart() throws {
        var (p,s,b) = try fixture()
        _ = b.observe(p,s,100)
        p.gcodeState = .finish
        s.phase = "finish"
        _ = b.observe(p,s,112)
        b = try JSONDecoder().decode(FilamentBook.self, from: JSONEncoder().encode(b))
        _ = b.observe(p,s,119)
        #expect(b.ui.rolls["0:0"]?.grams == 375)
        #expect(b.lastCounted == 90)
    }

    @Test func avoidUncertainCharges() throws {
        for reason in 0..<8 {
            var (p,s,b) = try fixture()
            _ = b.observe(p,s,100)
            p.gcodeState = .finish
            s.phase = "finish"
            switch reason {
            case 0: p.gcodeState = .failed
            case 1: s.weightAt = 20
            case 2: p.ams[0].trays[0].color = "B15533FF"
            case 3: s.trackingFree = false
            case 4: s.start = 12
            case 5: s.total = 99
            case 6: p.ams[0].trays[0].remainPercent = 62
            default: s.grams = [:]
            }
            _ = b.observe(p,s,112)
            #expect((b.ui.rolls["0:0"] ?? b.ui.stored.first)?.grams == 400)
        }
    }

    @Test func dryOnlyAfterContinuousHumidityAndDoNotRetry() throws {
        var (p,s,b) = try fixture()
        for t in stride(from:100, to:1900, by:10) {
            s.at = t
            let commands = b.observe(p,s,t)
            #expect(commands.isEmpty)
        }
        s.at = 1900
        let commands = b.observe(p,s,1900)
        #expect(commands == [.startDrying(ams:0,temperature:55,hours:8)])
        let next = b.observe(p,s,1910)
        #expect(next.isEmpty)
        b.manualStop(0)
        #expect(b.ui.holds == [0])
    }

    @Test func aHardwareErrorRestartsTheFullHumidityWait() throws {
        var (p,s,b) = try fixture()
        let topVent = try #require(HMSEntry(id:"0300_C000_0001_0003"))
        let airflow = try #require(HMSEntry(id:"0300_C100_0001_0001"))
        let diagnostic = try #require(HMSEntry(id:"0500_0600_0002_0006"))
        for t in stride(from:100, through:2050, by:10) {
            s.at = t
            if t == 1890 { p.hms = [topVent] }
            if t == 1950 { p.hms = [airflow] }
            let result = b.observe(p,s,t)
            #expect(result.isEmpty)
        }
        #expect(b.ui.reasons["0"] == "Waiting for printer error to clear")
        #expect(b.ui.holds.isEmpty && b.cycles["0"]?.above == nil)
        // A diagnostic-only report should not block an otherwise healthy unit.
        let adapter = try #require(HMSEntry(id:"0700_2500_0002_0001"))
        p.hms = [diagnostic,adapter]
        for t in stride(from:2060, through:3860, by:10) {
            s.at = t
            let result = b.observe(p,s,t)
            #expect(result.count == (t == 3860 ? 1 : 0))
        }
    }

    @Test func errorBeforeAutomaticStartInvalidatesAuthorizationAndStillAllowsStop() async throws {
        var (p,s,b) = try fixture()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let bridge = root.appendingPathComponent("bridge")
        try FileManager.default.createDirectory(at:bridge, withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:root) }
        s.at = Int(Date.now.timeIntervalSince1970)
        b.ui.dryingReady = true
        b.cycles["0"] = .init(pending:s.at)
        try JSONEncoder().encode(s).write(to:bridge.appendingPathComponent("source.json"))
        try JSONEncoder().encode(b).write(to:root.appendingPathComponent("filament.json"))
        let store = try FilamentStore(directory:root)
        let command = PrinterCommand.startDrying(ams:0,temperature:55,hours:8)
        #expect(await store.canStart(command,snapshot:p))
        let ready = ControlState(p)
        var empty = p
        empty.stage = nil
        empty.activeExtruderID = 0
        empty.extruders = PrinterSnapshot(report:["device":["extruder":["info":[["id":0,"info":0]]]]]).extruders
        #expect(empty.isPrintingWithoutFilament)
        #expect(ControlState(empty) != ready)
        #expect(await !store.canStart(command,snapshot:empty))
        var failed = p
        failed.printError = PrintError(code: 0x0300_8001)
        #expect(ControlState(failed) != ready)
        #expect(await !store.canStart(command,snapshot:failed))
        p.hms = [try #require(HMSEntry(id:"0300_C100_0001_0001"))]
        #expect(ControlState(p) != ready)
        #expect(await !store.canStart(command,snapshot:p))
        let report: JSONValue = ["ams":["ams":[["id":0,"dry_time":58]]]]
        p.ams = PrinterSnapshot(report:report).ams
        #expect(HTTPAPI.refusal(for:.stopDrying(ams:0),printer:p,alertTask:nil) == nil)
    }

    @Test func onlyAnAttemptedStartCanNeedAConfirmationHold() async throws {
        struct UncertainPublish: Error {}
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:root) }
        let store = try FilamentStore(directory:root,standalone:true,controls:true)
        let monitor = Monitor()
        let units: [JSONValue] = [0,1].map { id in
            ["id":.number(Double(id)), "humidity_raw":25, "info":"10002E03", "dry_time":0,
             "dry_setting":["dry_temperature":-1,"dry_duration":-1],"dry_sf_reason":[],
             "tray":[["id":0,"tray_type":"PLA","tray_color":"CAB000FF","drying_temp":55,"drying_time":8,
                      "tag_uid":"1111111111111111","tray_uuid":"11111111111111111111111111111111"],
                     ["id":1],["id":2],["id":3]]]
        }
        let data: JSONValue = ["print":["command":"push_status","msg":0,"gcode_state":"IDLE",
            "fun2":"20","ams":["tray_exist_bits":"11","ams":.array(units)]]]
        await monitor.receive(try data.data(),at:.now)
        let p = try #require(await monitor.snapshot)
        let now = Date.now
        _ = try await store.observe(p,at:now - 1801)
        var edit = Filament.Edit(.drying,revision:await store.view.revision)
        edit.enabled = true
        edit.threshold = 20
        edit.units = [0,1]
        try await store.edit(edit,p)
        for age in stride(from:1800,through:30,by:-30) {
            let observed = try await store.observe(p,at:now - Double(age))
            #expect(observed.commands.isEmpty)
        }
        let queued = try await store.observe(p,at:now)
        try #require(queued.commands.count == 2)
        do {
            try await store.dispatch(queued, monitor:monitor) { command, allowed in
                #expect(allowed())
                #expect(command == .startDrying(ams:0,temperature:55,hours:8))
                throw UncertainPublish()
            }
            Issue.record("Delivery outcome was lost")
        } catch is UncertainPublish {}
        let later = try await store.observe(p,at:now + 130)
        #expect(later.commands.isEmpty)
        #expect(await store.view.holds == [0])
    }

    @Test func settingChangesRevokeUnsentAutomaticStarts() async throws {
        for mode in ["disable", "deselect", "threshold", "stop"] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
            defer { try? FileManager.default.removeItem(at:root) }
            var (p,_,b) = try fixture()
            p.ams[0].trays[0].tagged = true
            p.ams[0].trays[0].dryingDegrees = 55
            p.ams[0].trays[0].dryingHours = 8
            try JSONEncoder().encode(b).write(to:root.appendingPathComponent("filament.json"))
            let store = try FilamentStore(directory:root,standalone:true,controls:true)
            let now = Date.now
            for age in stride(from:1800,through:30,by:-30) {
                let tick = try await store.observe(p,at:now - Double(age))
                #expect(tick.commands.isEmpty)
            }
            let queued = try await store.observe(p,at:now)
            let command = try #require(queued.commands.first)
            #expect(await store.canStart(command,snapshot:p))
            #expect(queued.permits(command))
            // Another client changes the policy after canStart, before publish.
            if mode == "stop" {
                try await store.manualStop(0)
            } else {
                var edit = Filament.Edit(.drying,revision:await store.view.revision)
                edit.enabled = mode != "disable"
                edit.threshold = mode == "threshold" ? 21 : 20
                edit.units = mode == "deselect" ? [] : [0]
                try await store.edit(edit,p)
            }
            #expect(!queued.permits(command))
            try await store.discardUnsent(command,from:queued)
            let later = try await store.observe(p,at:now + 150)
            #expect(later.commands.isEmpty)
            let view = await store.view
            #expect(view.holds == (mode == "stop" ? [0] : []))
            #expect(view.history.allSatisfy { !$0.note.contains("unconfirmed") })
        }
    }

    @Test func noDryingOnMissingDataOrCompetingOwner() throws {
        for reason in 0..<9 {
            var (p,s,b) = try fixture()
            if reason == 0 { s.dryingFree = false }
            if reason == 1 { p.ams[0].trays[0].occupied = nil }
            if reason == 2 { b.manualStop(0) }
            if reason == 3 { p.ams[0].humidityPercent = 20 }
            if reason == 4 { s.trays = [:] }
            if reason == 5 { b.ui.autoDry = false }
            if reason == 7 { p.ams[0].supportsDrying = false }
            if reason == 8 { p.ams[0].supportsDrying = nil }
            for t in stride(from:100, through:2000, by:10) {
                if reason != 6 { s.at = t }
                let commands = b.observe(p,s,t)
                #expect(commands.isEmpty)
            }
        }
    }

    @Test func atomicSettlementAndRevisionOnDisk() async throws {
        var (p,s,b) = try fixture()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let bridge = dir.appendingPathComponent("bridge")
        try FileManager.default.createDirectory(at:bridge, withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:dir) }
        let seed = FilamentStore.Seed(rolls:b.ui.rolls, lastCounted:0, threshold:20, units:[0])
        try JSONEncoder().encode(seed).write(to:dir.appendingPathComponent("filament-seed.json"))
        let source = bridge.appendingPathComponent("source.json")
        try JSONEncoder().encode(s).write(to:source)
        var store = try FilamentStore(directory:dir)
        _ = try await store.observe(p,at:Date(timeIntervalSince1970:100))
        let before = await store.view
        #expect(before.trackingReady)
        p.gcodeState = .finish
        s.phase = "finish"
        try JSONEncoder().encode(s).write(to:source)
        _ = try await store.observe(p,at:Date(timeIntervalSince1970:115))
        store = try FilamentStore(directory:dir)
        _ = try await store.observe(p,at:Date(timeIntervalSince1970:120))
        let after = await store.view
        #expect(after.rolls["0:0"]?.grams == 375)
        var edit = Filament.Edit(.deduct, revision:before.revision)
        edit.enabled = false
        do {
            try await store.edit(edit,p)
            Issue.record("Stale revision accepted")
        } catch is InventoryConflict {}
        edit.revision = after.revision
        try await store.edit(edit,p)
        let updated = await store.view
        #expect(!updated.deduct)
    }

    @Test func holdUnknownAndUnconfirmedDrying() throws {
        var (p,s,b) = try fixture()
        p.ams[0].trays[0].type = "Unverified"
        s.trays["0:0"]?.type = "Unverified"
        s.trays["0:0"]?.temperature = 0
        #expect(s.plan(p.ams[0]) == nil)
        (p,s,b) = try fixture()
        for t in stride(from:100, through:2040, by:10) {
            s.at = t
            let commands = b.observe(p,s,t)
            #expect(commands.count == (t == 1900 ? 1 : 0))
        }
        #expect(b.ui.holds == [0])
        #expect(b.ui.history.first?.review == true)
    }

    @Test func aReplacementKeepsOldBalanceAndForcesReview() throws {
        var (p,s,b) = try fixture()
        _ = b.observe(p,s,100)
        var edit = Filament.Edit(.replace, revision:b.ui.revision)
        edit.bay = "0:0"
        edit.id = b.ui.rolls["0:0"]?.id
        edit.name = "New spool"
        edit.capacity = 500
        edit.grams = 498
        edit.material = "PLA"
        edit.color = "AABBCCFF"
        try b.edit(edit,p)
        p.gcodeState = .finish
        s.phase = "finish"
        _ = b.observe(p,s,110)
        #expect(b.ui.rolls["0:0"]?.grams == 498)
        #expect(b.ui.rolls["0:0"]?.id != edit.id)
        #expect(b.ui.stored.first?.grams == 400)
        #expect(b.ui.history.first?.review == true)
    }

    @Test func materialWriteGuardsAndReadback() throws {
        var (p,s,b) = try fixture()
        let old = p.ams[0].trays[0]
        let change = MaterialChange(unit:0,tray:old,profile:"GFG99",color:"AC1100FF")
        let payload = try PrinterCommand.setMaterial(change).payload(sequenceID:"2")
        #expect(payload["print"]?["command"]?.string == "ams_filament_setting")
        #expect(payload["print"]?["nozzle_temp_min"]?.int == 220)
        p.ams[0].trays[0].tagged = false
        #expect(change.refusal(p) != nil)
        p.gcodeState = .idle
        #expect(change.refusal(p) == nil)
        p.ams[0].trays[0].tagged = true
        #expect(change.refusal(p) != nil)
        p.ams[0].trays[0].tagged = false
        b.pendingMaterial = .init(change:change, expires:125, rollID:b.ui.rolls["0:0"]?.id)
        p.ams[0].trays[0].type = "PETG"
        _ = b.observe(p,s,100)
        #expect(b.ui.rolls["0:0"]?.type == "PLA")
        p.ams[0].trays[0].profileID = "GFG99"
        p.ams[0].trays[0].color = change.color
        _ = b.observe(p,s,103)
        #expect(b.ui.rolls["0:0"]?.type == "PETG")
        #expect(b.ui.rolls["0:0"]?.grams == 400)
        #expect(b.pendingMaterial == nil)
        #expect(MaterialProfile.find("GFL99")?.selectable == true)
        #expect(MaterialProfile.find("unknown") == nil)
    }


    @Test func oneShotProfileRequiresMatchingSuccessfulFinish() throws {
        for outcome in ["success","swap","failure","tagged","cancel","otherTask"] {
            var (p,s,b) = try fixture()
            p.ams[0].trays[0].tagged = false
            p.ams[0].trays[0].profileID = "GFA16"
            _ = b.observe(p,s,100)
            var e = Filament.Edit(.queueProfile,revision:b.ui.revision)
            e.runStart = s.start
            e.material = "GFL99"
            e.bay = "0:0"
            e.color = "AABBCCFF"
            e.id = b.ui.rolls["0:0"]?.id
            try b.edit(e,p)
            let early = b.observe(p,s,103)
            #expect(early.isEmpty)
            b = try JSONDecoder().decode(FilamentBook.self, from: JSONEncoder().encode(b))
            if outcome == "cancel" { try b.edit(.init(.cancelProfile,revision:b.ui.revision),p) }
            if outcome == "swap" { b.ui.rolls["0:0"]?.id = "changed" }
            if outcome == "tagged" { p.ams[0].trays[0].tagged = true }
            if outcome == "otherTask" { p.taskID = "other" }
            p.gcodeState = outcome == "failure" ? .failed : .finish
            s.phase = "finish"
            let sent = b.observe(p,s,110)
            #expect(sent.count == (outcome == "success" ? 1 : 0))
            if let command = sent.first {
                let body = try command.payload(sequenceID:"5")["print"]
                #expect(body?["nozzle_temp_max"]?.int == MaterialProfile.find("GFL99")?.high)
                #expect(body?["tray_color"]?.string == "AABBCCFF")
                #expect(body?["setting_id"]?.string == "")
            }
            let late = b.observe(p,s,111)
            #expect(late.isEmpty)
        }
    }
}

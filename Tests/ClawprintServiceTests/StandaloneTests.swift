import BambuKit
import Foundation
import Testing
@testable import ClawprintService

struct StandaloneTests {
    func print(_ state: String = "RUNNING") -> PrinterSnapshot {
        PrinterSnapshot(report:["subtask_name":"Planter","task_id":"4","gcode_state":.string(state),
          "plate_idx":1,"mapping":[0],"stat":"0",
          "ams":["tray_exist_bits":"1","ams":[["id":0,"humidity_raw":29,"tray":[
            ["id":0,"tray_type":"PLA","tray_color":"001122FF","remain":-1,"drying_temp":55,"drying_time":8,
             "tag_uid":"0000000000000000","tray_uuid":"00000000000000000000000000000000"],
            ["id":1],["id":2],["id":3]]]]]])
    }

    @Test func freshStandaloneInventoryAndDoor() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:dir) }
        let store = try FilamentStore(directory:dir,standalone:true,controls:false)
        var p = print()
        let first = try await store.observe(p)
        #expect(first.commands.isEmpty)
        let f = await store.view
        #expect(f.trackingReady && !f.dryingReady && !f.autoDry && !f.deduct)
        var e = Filament.Edit(.save,revision:f.revision)
        e.bay = "0:0"; e.capacity = 1000; e.grams = 525; e.name = "Indigo"; e.color = "001122FF"; e.material = "PLA"
        try await store.edit(e,p)
        p.gcodeState = .finish
        _ = try await store.observe(p)
        #expect(await !store.collected(p))
        p.doorOpen = true
        _ = try await store.observe(p)
        #expect(await store.collected(p))
        let restart = try FilamentStore(directory:dir,standalone:true,controls:false)
        _ = try await restart.observe(p)
        #expect(await restart.view.rolls["0:0"]?.grams == 525)
        #expect(await restart.collected(p))
        p.taskID = "other"
        _ = try await restart.observe(p)
        #expect(await !restart.collected(p))
    }

    @Test func debitOnceAndIgnoreChangedMapping() throws {
        for changed in [false,true] {
            var b = FilamentBook()
            b.ui.trackingOwned = true
            b.ui.rolls["0:0"] = .init(name:"Indigo",type:"PLA",color:"001122FF",capacity:1000,grams:300)
            var p = print()
            let s = b.standalone(p,now:100,controls:true,usage:true,result:nil)
            #expect(s.plan(p.ams[0]) == nil)
            _ = b.observe(p,s,100)
            let q = try #require(b.local?.request)
            let result = UsageResult(request:q,grams:["0:0":35],total:35,at:101)
            if changed {
                p.filamentSlots = [TraySlot(ams:0,tray:1)]
                _ = b.standalone(p,now:102,controls:true,usage:true,result:result)
                p.filamentSlots = [TraySlot(ams:0,tray:0)]
            }
            p.gcodeState = .finish
            for now in [105,110,800] {
                let s = b.standalone(p,now:now,controls:true,usage:true,result:result)
                _ = b.observe(p,s,now)
            }
            #expect(b.ui.rolls["0:0"]?.grams == (changed ? 300 : 265))
            #expect(b.settlements.count == 1)
        }
    }

    @Test func operatorOptOutSurvivesRestartWhilePrinterOffline() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:dir) }
        var file = FilamentBook()
        file.ui.autoDry = true
        file.ui.units = [0,128]
        file.ui.deduct = true
        try JSONEncoder().encode(file).write(to:dir.appendingPathComponent("filament.json"))
        _ = try FilamentStore(directory:dir,standalone:true,controls:false,usage:false)
        let restart = try FilamentStore(directory:dir,standalone:true,controls:true,usage:true)
        let view = await restart.view
        #expect(!view.autoDry && !view.deduct)
    }
}

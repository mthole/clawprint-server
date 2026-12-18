import BambuKit
import Foundation
import Testing
@testable import ClawprintService

struct ReplacementTests {
    let key = "0:0"
    let layer = 183
    let total = 447.95

    func fixture() throws -> (FilamentBook,PrinterSnapshot,UsageResult,PrinterEvent) {
        var (b,p) = SupplyTests().make()
        p.totalLayers = 523
        p.layer = 170
        p.filamentSlots = [TraySlot(ams:0,tray:0)]
        let s = b.standalone(p,now:100,controls:true,usage:true,result:nil)
        _ = b.observe(p,s,100)
        let q = try #require(b.local?.request)
        var result = UsageResult(request:q,grams:[key:total],total:total,at:101)
        var path = [Double](repeating:0,count:524)
        path[182] = 248.2818
        path[183] = 249.0068
        for i in 184...523 { path[i] = total }
        result.layerGrams = [key:path]
        p.ams[0].trays[0].occupied = false
        _ = b.observe(p,b.standalone(p,now:110,controls:true,usage:true,result:result),110)
        #expect(b.ui.stored.count == 1)
        let event = PrinterEvent(kind:.paused,at:Date(timeIntervalSince1970:120),jobName:p.jobName,
                                 layer:layer,totalLayers:523,code:"runout",taskID:p.taskID)
        p.layer = 190
        p.ams[0].trays[0].occupied = true
        return (b,p,result,event)
    }

    func edit(_ b: FilamentBook, position: Int?) -> Filament.Edit {
        var change = Filament.Edit(.save,revision:b.ui.revision)
        change.bay = key
        change.id = b.ui.rolls[key]?.id
        change.name = "Replacement"
        change.material = "PLA"
        change.color = "001122FF"
        change.capacity = 1000
        change.grams = 350
        change.fromRunoutLayer = position
        return change
    }

    @Test func aSecondPhysicalSwapCannotReuseTheFirstRunout() throws {
        var (b,p,result,event) = try fixture()
        let src = b.standalone(p,now:150,controls:true,usage:true,result:result)
        b.observeReplacement(p,source:src,events:[event])
        try b.edit(edit(b,position:layer),p)
        p.ams[0].trays[0].occupied = false
        _ = b.observe(p,src,160)
        p.ams[0].trays[0].occupied = true
        b.observeReplacement(p,source:src,events:[event])
        #expect(b.run?.split == nil)
        #expect(b.run?.splitInvalid == true)
        var stale = b
        #expect(throws:InventoryConflict.self) { try stale.edit(edit(stale,position:layer),p) }
        try b.edit(edit(b,position:nil),p)
        p.gcodeState = .finish
        let source = b.standalone(p,now:200,controls:true,usage:true,result:result)
        _ = b.observe(p,source,200)
        #expect(b.ui.rolls[key]?.grams == 350)
        #expect(b.ui.history.contains { $0.review })
    }

    @Test func recoveredSingleSwapSettlesOnceAndOnlyForTheTail() throws {
        var (b,p,result,event) = try fixture()
        // A pre-upgrade app has already saved the loaded weight.
        try b.edit(edit(b,position:nil),p)
        let s = b.standalone(p,now:150,controls:true,usage:true,result:result)
        b.observeReplacement(p,source:s,events:[event])
        #expect(b.run?.split?.layer == layer)
        let bad = edit(b,position:175)
        var scratch = b
        #expect(throws:InventoryConflict.self) { try scratch.edit(bad,p) }
        try b.edit(edit(b,position:layer),p)
        #expect(b.ui.stored.first?.grams == 0)
        #expect(b.ui.rolls[key]?.grams == 350)
        #expect(b.run?.split?.replacement == b.ui.rolls[key]?.id)
        b = try JSONDecoder().decode(FilamentBook.self,from:JSONEncoder().encode(b))
        p.gcodeState = .finish
        for now in [200,203] {
            let source = b.standalone(p,now:now,controls:true,usage:true,result:result)
            _ = b.observe(p,source,now)
        }
        let final = try #require(b.ui.rolls[key]?.grams)
        #expect(abs(final-150.6943) < 0.001)
        #expect(b.settlements.count == 1)
        #expect(b.ui.history.filter { ($0.delta ?? 0) < 0 && $0.roll == b.ui.rolls[key]?.id }.count == 1)
    }

    @Test(arguments:["missing","wrongJob","otherPause","differentLayers","nonMonotonic","skip","disabled","multiple"])
    func rejectUnverifiedSplits(_ why:String) throws {
        var (b,p,result,event) = try fixture()
        switch why {
        case "missing": result.layerGrams = nil
        case "wrongJob": event.taskID = "different"
        case "otherPause": event.code = nil
        case "differentLayers": event.totalLayers = 430
        case "nonMonotonic": result.layerGrams?[key]?[90] = 250
        case "skip": p.skippedObjects = true
        case "disabled": b.ui.deduct = false
        default: break
        }
        let src = b.standalone(p,now:150,controls:true,usage:true,result:result)
        b.observeReplacement(p,source:src,events:why=="multiple" ? [event,event] : [event])
        #expect(b.run?.split == nil)
    }

    @Test(arguments:["currentWeight","anotherRoll","abort","skip","mapping","secondRunout","anotherPrint"])
    func protectChangedOrUncertainBalance(_ why:String) throws {
        var (b,p,result,event) = try fixture()
        let src = b.standalone(p,now:150,controls:true,usage:true,result:result)
        b.observeReplacement(p,source:src,events:[event])
        try b.edit(edit(b,position:layer),p)
        if why == "currentWeight" { try b.edit(edit(b,position:nil),p) }
        if why == "anotherRoll" { b.ui.rolls[key]?.id = UUID().uuidString }
        if why == "skip" { p.skippedObjects = true }
        if why == "mapping" { p.filamentSlots = [TraySlot(ams:1,tray:0)] }
        if why == "secondRunout" { b.observeReplacement(p,source:src,events:[event,event]) }
        if why == "anotherPrint" { p.taskID = "next" }
        p.gcodeState = why == "abort" ? .failed : .finish
        let source = b.standalone(p,now:200,controls:true,usage:true,result:result)
        _ = b.observe(p,source,200)
        #expect(b.ui.rolls[key]?.grams == 350)
    }
}

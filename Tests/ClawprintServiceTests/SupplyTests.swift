import BambuKit
import Foundation
import Testing
@testable import ClawprintService

struct SupplyTests {
    func make() -> (FilamentBook, PrinterSnapshot) {
        var b = FilamentBook()
        b.ui.trackingOwned = true
        b.ui.dryingOwned = true
        b.ui.rolls["0:0"] = .init(name:"Blue", type:"PLA", color:"001122FF",capacity:750,grams:75)
        var p = StandaloneTests().print()
        p.totalLayers = 84
        return (b,p)
    }

    @Test func combinedShortageOnlyOnceAndNeverOnRestart() throws {
        var (b,p) = make()
        let source = b.standalone(p,now:100,controls:true,usage:true,result:nil)
        _ = b.observe(p,source,100)
        let q = try #require(b.local?.request)
        #expect(q.layers == 84)
        let result = UsageResult(request:q,grams:["0:0":109.4],total:109.4,at:103)
        for now in [103,110,201] {
            let src = b.standalone(p,now:now,controls:true,usage:true,result:result)
            _ = b.observe(p,src,now)
            let warning = b.checkSupply(p,src)
            #expect((warning?.kind == .filamentShortage) == (now == 103))
            if let warning { #expect(warning.body.contains("35 g short")) }
            #expect(b.local?.supply?.status == "short")
            b = try JSONDecoder().decode(FilamentBook.self,from:JSONEncoder().encode(b))
        }
        p.gcodeState = .finish
        let src = b.standalone(p,now:206,controls:true,usage:true,result:result)
        _ = b.observe(p,src,206)
        #expect(b.ui.rolls["0:0"]?.grams == 0)
        #expect(b.settlements.count == 1)
    }

    @Test func unknownIsNotZeroOrEnoughAndRFIDUsesItsOwnCapacity() throws {
        var (b,p) = make()
        b.ui.rolls = [:]
        let src = b.standalone(p,now:100,controls:true,usage:true,result:nil)
        _ = b.observe(p,src,100)
        #expect(b.checkSupply(p,src) == nil)
        #expect(b.local?.supply == nil)
        let q = try #require(b.local?.request)
        let result = UsageResult(request:q,grams:["0:0":99],total:99,at:101)
        let fresh = b.standalone(p,now:101,controls:true,usage:true,result:result)
        #expect(b.checkSupply(p,fresh) == nil)
        #expect(b.local?.supply?.status == "unknown")
        p.ams[0].trays[0].tagged = true
        p.ams[0].trays[0].capacityGrams = 750
        p.ams[0].trays[0].remainPercent = 12
        #expect(b.checkSupply(p,fresh)?.kind == .filamentShortage)
        #expect(b.local?.supply?.bays.first?.available == 90)
    }

    @Test func trayEmptiesBeforePurgeAndPauseNeedsOneReviewEvenAfterRestart() throws {
        var (b, p) = make()
        let original = try #require(b.ui.rolls["0:0"])
        func accept(_ time: Int) {
            let source = b.standalone(p,now:time,controls:true,usage:true,result:nil)
            _ = b.observe(p,source,time)
        }
        accept(100)
        p.ams[0].trays[0].occupied = false
        accept(102)
        #expect(b.ui.stored.first?.id == original.id)
        p.hms = [.init(attr:0x0700_2000,code:0x0003_0001)]
        accept(479)
        p.hms = []
        accept(483)
        b = try JSONDecoder().decode(FilamentBook.self, from:JSONEncoder().encode(b))
        p.gcodeState = .pause
        p.printError = .init(code:0x0700_8011)
        accept(505)
        #expect(b.ui.history.filter { $0.review && $0.note.contains("review the split") }.count == 1)
        #expect(b.ui.stored.filter { $0.id == original.id }.count == 1)
        #expect(b.run?.uncertain == ["0:0"])
        p.ams[0].trays[0].occupied = true
        b.ui.rolls["0:0"] = .init(name:"Replacement",type:"PLA",color:"001122FF",capacity:1000,grams:1000)
        p.gcodeState = .running
        p.printError = nil
        accept(515)
        #expect(b.ui.rolls["0:0"]?.grams == 1000)
        #expect(b.ui.rolls["0:0"]?.id != original.id)
    }

    @Test func confirmedRunoutProtectsSameColorReplacement() throws {
        var (b,p) = make()
        let source = b.standalone(p,now:100,controls:true,usage:true,result:nil)
        _ = b.observe(p,source,100)
        let q = try #require(b.local?.request)
        let old = try #require(b.ui.rolls["0:0"]?.id)
        let result = UsageResult(request:q,grams:["0:0":100],total:100,at:101)
        p.gcodeState = .pause
        p.printError = .init(code:0x0700_8011)
        for now in [105,106] {
            let fresh = b.standalone(p,now:now,controls:true,usage:true,result:result)
            _ = b.observe(p,fresh,now)
        }
        #expect(b.run?.uncertain.contains("0:0") == true)
        #expect(b.ui.rolls["0:0"] == nil)
        #expect(b.ui.stored.filter { $0.id == old }.count == 1)
        b.ui.rolls["0:0"] = .init(name:"New",type:"PLA",color:"001122FF",capacity:750,grams:750)
        p.gcodeState = .running
        p.printError = nil
        for now in [110,150,155] {
            if now >= 150 { p.gcodeState = .finish }
            let fresh = b.standalone(p,now:now,controls:true,usage:true,result:result)
            _ = b.observe(p,fresh,now)
        }
        #expect(b.ui.rolls["0:0"]?.grams == 750)
        #expect(b.settlements.count == 1 && b.ui.history.contains(where:\.review))
    }

    @Test func skipInvalidatesAndOldRunoutDoesNotUnload() throws {
        var (b,p) = make()
        p.printError = .init(code:0x0700_8011)
        let source = b.standalone(p,now:100,controls:true,usage:true,result:nil)
        _ = b.observe(p,source,100)
        let q = try #require(b.local?.request)
        let result = UsageResult(request:q,grams:["0:0":99],total:99,at:101)
        p.skippedObjects = true
        let changed = b.standalone(p,now:101,controls:true,usage:true,result:result)
        _ = b.observe(p,changed,101)
        #expect(changed.grams.isEmpty && b.ui.rolls["0:0"]?.grams == 75)
    }

    @Test func migratedHeatPermissionIsForExactlyOneRoll() throws {
        var (b,p) = make()
        let unit = p.ams[0]
        let old = try #require(b.ui.rolls["0:0"])
        b.dryingApprovals = [old.id:.init(type:old.type,color:old.color,temperature:55,hours:8)]
        #expect(b.standalone(p,now:100,controls:true,usage:true,result:nil).plan(unit)?.temperature == 55)
        b.ui.rolls["0:0"] = .init(name:"Another",type:"PLA",color:"001122FF",capacity:750,grams:600)
        #expect(b.standalone(p,now:101,controls:true,usage:true,result:nil).plan(unit) == nil)
        b.ui.rolls["0:0"] = old
        b.dryingApprovals?[old.id]?.temperature = 90
        #expect(b.standalone(p,now:102,controls:true,usage:true,result:nil).plan(unit) == nil)
    }
}

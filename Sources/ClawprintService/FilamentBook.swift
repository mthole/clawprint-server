import BambuKit
import Foundation

struct FilamentBook: Codable, Equatable, Sendable {
    struct Run: Codable, Equatable {
        var start: Int
        var name: String
        var task: String?
        var rolls: [String: String]
        var uncertain = Set<String>()
        // Optional so ledgers saved before runout reviews still decode.
        var runoutReviewLogged: Bool?
        var split: Split?
        var splitInvalid: Bool?
        var finishedAt: Int?
    }
    struct Cycle: Codable, Equatable {
        var above: Int?
        var coolingUntil: Int?
        var active = false
        var pending: Int?
    }
    var ui = Filament()
    struct Settlement: Codable, Equatable {
        let run: Run
        let grams: [String:Double]?
        let received: Int
        let result: String
    }
    var settlements: [Settlement] = []
    struct PendingMaterial: Codable, Equatable {
        var change: MaterialChange
        var expires: Int
        var rollID: String?
    }
    var pendingMaterial: PendingMaterial?
    var lastCounted = 0
    var run: Run?
    var local: LocalRun?
    var cycles: [String: Cycle] = [:]
    // Only explicitly approved legacy rolls can supply a missing RFID preset.
    // Approval is keyed by roll UUID and expires on a material or colour change.
    var dryingApprovals: [String: FilamentSource.Material]?
    var lastSample: Int?
    var now = 0

    mutating func log(_ text: String, roll: String? = nil, delta: Double? = nil, review: Bool = false) {
        ui.history.insert(.init(text, date: Date(timeIntervalSince1970: Double(now)), roll: roll, delta: delta, review: review), at: 0)
        ui.revision += 1
    }

    mutating func unload(_ key: String, review: Bool = false) {
        guard let roll = ui.rolls.removeValue(forKey: key) else { return }
        run?.uncertain.insert(key)
        // The replacement for a recorded pause cannot be transferred again.
        // Even a same-colour refill must be reconciled separately.
        if let split = run?.split, split.bay == key, split.replacement == roll.id {
            run?.split = nil
            run?.splitInvalid = true
            log("Replacement changed again · check usage after printing", roll:roll.id, review:true)
        }
        ui.stored.insert(roll, at: 0)
        log("\(roll.name) moved to storage", roll: roll.id, review: review)
    }

    mutating func observe(_ p: PrinterSnapshot, _ source: FilamentSource?, _ timestamp: Int) -> [PrinterCommand] {
        now = timestamp
        let bays = p.bays
        if let pending = pendingMaterial {
            let change = pending.change
            let key = change.key
            if now > pending.expires || p.isPrinting || bays[key]?.occupied == false {
                pendingMaterial = nil
                log("Material update unconfirmed. Check the printer.", review: true)
            } else if let tray = bays[key], change.confirmed(tray), let type = tray.type {
                if var roll = ui.rolls[key], roll.id == pending.rollID {
                    roll.type = type
                    roll.color = change.color
                    ui.rolls[key] = roll
                }
                pendingMaterial = nil
                log("Printer confirmed \(tray.profileName) · #\(change.color.prefix(6))", roll: pending.rollID)
            }
        }
        for (key, roll) in ui.rolls {
            guard let tray = bays[key], tray.occupied != nil else { continue }
            if pendingMaterial?.change.key == key && tray.canConfigure { continue }
            if !roll.matches(tray) { unload(key, review: true) }
        }
        let fresh = source.flatMap { $0.isFresh(now) ? $0 : nil }
        ui.sourceFresh = fresh != nil
        ui.trackingReady = ui.trackingOwned && fresh?.trackingFree == true
        ui.dryingReady = ui.dryingOwned && fresh?.dryingFree == true
        account(p, fresh)
        if let lastSample, now - lastSample > 30 || now < lastSample {
            for key in Array(cycles.keys) { cycles[key]?.above = nil }
        }
        lastSample = now
        var commands: [PrinterCommand] = []
        if let queued = ui.queuedProfile {
            let change = queued.change
            let key = change.key
            let tray = bays[key]
            let settled = settlements.last?.run
            let job = run ?? settled
            let changed = job?.start != queued.start || job?.name != p.jobName ||
                ui.rolls[key]?.id != queued.rollID || tray?.occupied == false ||
                (tray?.occupied == true && (tray?.profileID != change.previousProfile || tray?.color != change.previousColor || tray?.tagged == true))
            if changed || p.gcodeState == .failed || p.gcodeState == .idle || now - queued.start > 86400 {
                ui.queuedProfile = nil
                log("Scheduled profile skipped · print or roll changed",review:true)
            } else if p.gcodeState == .finish, run == nil, let job, let finished = job.finishedAt,
                      now - finished > 600 {
                ui.queuedProfile = nil
                log("Scheduled profile expired · check the tray",review:true)
            } else if p.gcodeState == .finish, run == nil, let job, job.finishedAt != nil,
                      job.task == nil || p.taskID == job.task,
                      let fresh, fresh.phase == "finish", fresh.start == queued.start, fresh.job == job.name,
                      let tray, fresh.matches(key,tray), change.refusal(p) == nil, pendingMaterial == nil {
                // Commit consumption of the request before the sole send attempt.
                ui.queuedProfile = nil
                pendingMaterial = .init(change:change,expires:now+25,rollID:queued.rollID)
                log("Requesting scheduled profile · waiting for printer",roll:queued.rollID)
                commands.append(.setMaterial(change))
            }
        }
        let blocked = p.blocksAutomaticDrying
        for unit in p.ams {
            let key = String(unit.id)
            var cycle = cycles[key] ?? Cycle()
            let result = evaluate(unit, fresh, &cycle, blocked: blocked)
            ui.reasons[key] = result.0
            if let command = result.1 { commands.append(command) }
            cycles[key] = cycle
        }
        for key in Array(cycles.keys) where !p.ams.contains(where: { String($0.id) == key }) {
            cycles[key]?.above = nil
        }
        return commands
    }

    private mutating func account(_ p: PrinterSnapshot, _ source: FilamentSource?) {
        if let active = run, p.isPrinting, (p.taskID != nil && active.task != nil && p.taskID != active.task) ||
            (p.jobName != nil && active.name != p.jobName) {
            settle(active, "Print changed before reconciliation", review: true)
        }
        if p.isPrinting, let s = source, s.job == p.jobName, ["running","pause","prepare"].contains(s.phase),
           s.start > lastCounted, s.start <= now, s.start > 0 {
            if let active = run, active.start != s.start { settle(active, "Print changed", review: true) }
            if run == nil, s.start > lastCounted {
                run = Run(start:s.start, name:s.job, task:p.taskID, rolls:ui.rolls.mapValues(\.id))
            }
        }
        guard var job = run else { return }
        if p.gcodeState == .failed || p.gcodeState == .idle && job.finishedAt == nil {
            settle(job, "Unfinished print", review: true)
            return
        }
        if p.gcodeState == .finish && job.finishedAt == nil {
            guard p.jobName == job.name, job.task == nil || p.taskID == nil || job.task == p.taskID else {
                settle(job, "Finish could not be matched", review: true)
                return
            }
            job.finishedAt = now
            run = job
        }
        guard let finished = job.finishedAt else { return }
        if !ui.deduct, local != nil {
            settle(job,"Finished · manual tracking")
            return
        }
        guard let s = source, s.phase == "finish", s.start == job.start, s.job == job.name,
              s.weightAt >= job.start, s.weightAt <= now, s.total > 0,
              s.grams.values.allSatisfy({ $0 >= 0 && $0.isFinite }),
              abs(s.grams.values.reduce(0,+) - s.total) <= 0.1, !s.grams.isEmpty else {
            if now - finished >= 600 { settle(job, "Missing or inconsistent usage", review: true) }
            return
        }
        guard ui.trackingOwned, s.trackingFree, ui.deduct else {
            settle(job, "Automatic deductions inactive", usage:s.grams)
            return
        }
        var changed = false
        var review = false
        for (key, used) in s.grams where used > 0 {
            guard let t = p.bays[key] else { review = true; continue }
            if t.remainPercent != nil && job.rolls[key] == nil { continue }
            guard var roll = ui.rolls[key], roll.matches(t), s.matches(key,t) else { review = true; continue }
            let split = replacementDebit(job, key:key, roll:roll, source:s)
            guard split != nil || (job.rolls[key] == roll.id && !job.uncertain.contains(key)) else {
                review = true
                continue
            }
            let due = split ?? used
            let debit = min(due, roll.grams)
            roll.grams -= debit
            ui.rolls[key] = roll
            let note = split == nil ? "" : " · estimated from layer \(job.split?.layer ?? 0)"
            log("\(job.name) · \(roll.name)\(note)", roll: roll.id, delta: -debit, review: debit < due)
            changed = true
        }
        settle(job, review ? "Check changed or unassigned roll" : changed ? nil : "Printer-reported rolls only", review: review, usage:s.grams)
    }

    private mutating func settle(_ job: Run, _ note: String?, review: Bool = false, usage: [String:Double]? = nil) {
        settlements.append(.init(run:job, grams:usage, received:now, result:note ?? "Deducted"))
        if let note { log("\(job.name) · \(note)", review: review) }
        lastCounted = max(lastCounted, job.start)
        run = nil
    }

    mutating func manualStop(_ id: Int) {
        if !ui.holds.contains(id) { ui.holds.append(id) }
        cycles[String(id)]?.pending = nil
        cycles[String(id)]?.above = nil
        log("Automatic drying held after stop request")
    }

    private mutating func evaluate(_ unit: AMSUnit, _ source: FilamentSource?, _ cycle: inout Cycle,
                                   blocked: Bool) -> (String, PrinterCommand?) {
        if unit.drying != nil {
            if cycle.pending != nil { log("\(unit.displayName) · Auto-dry confirmed after 30 min above \(ui.threshold)%") }
            cycle = Cycle(active:true)
            return ("Drying", nil)
        }
        if cycle.active {
            cycle.active = false
            cycle.coolingUntil = now + 3600
        }
        if let pending = cycle.pending {
            if now - pending >= 120 {
                manualStop(unit.id)
                cycle.pending = nil
                log("\(unit.displayName) · Start unconfirmed, automatic drying held", review:true)
            }
            return ("Waiting for printer confirmation", nil)
        }
        func wait(_ text: String) -> (String, PrinterCommand?) {
            cycle.above = nil
            return (text, nil)
        }
        guard unit.supportsDrying == true else { return wait("No dryer reported") }
        guard ui.dryingOwned, ui.autoDry, ui.units.contains(unit.id) else { return wait("Manual only") }
        guard !ui.holds.contains(unit.id) else { return wait("Held after stop") }
        guard !blocked else { return wait("Waiting for printer error to clear") }
        guard let source else { return wait("Waiting for material data") }
        guard source.dryingFree else { return wait("Managed by Home Assistant") }
        guard let h = unit.humidityPercent, (1...100).contains(h) else { return wait("Waiting for humidity") }
        guard h > ui.threshold else { return wait("At or below threshold") }
        guard let plan = source.plan(unit) else { return wait("Check loaded materials") }
        if cycle.above == nil { cycle.above = now }
        if let until = cycle.coolingUntil, now < until { return ("One-hour cooldown",nil) }
        guard let above = cycle.above, now - above >= 1800 else { return ("Waiting for 30 minutes above threshold",nil) }
        cycle.above = nil
        cycle.pending = now
        return ("Starting dryer", .startDrying(ams:unit.id, temperature:plan.temperature, hours:plan.hours))
    }
}

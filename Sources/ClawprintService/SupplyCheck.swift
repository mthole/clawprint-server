import BambuKit
import Foundation

/// Frozen at the first verified slice. A live remaining balance cannot be
/// compared to the whole original job after it has started consuming filament.
struct SupplyCheck: Codable, Equatable, Sendable {
    struct Bay: Codable, Equatable, Sendable {
        let key: String
        let name: String
        let required: Double
        let available: Double?
        var shortage: Int? {
            guard let available, required > available else { return nil }
            return Int((required - available).rounded(.up))
        }
    }
    let bays: [Bay]
    let status: String
    let at: Int
}

extension FilamentBook {
    mutating func checkSupply(_ p: PrinterSnapshot, _ source: FilamentSource?) -> PrinterEvent? {
        guard p.isPrinting, var session = local, session.matches(p), !session.changed,
              session.supply == nil || session.supply?.status == "unknown",
              let job = run, job.start == session.start, job.uncertain.isEmpty,
              let s = source, s.start == job.start, s.total > 0, !s.grams.isEmpty else { return nil }
        let previous = session.supply
        let trays = p.bays
        var list: [SupplyCheck.Bay] = []
        for key in s.grams.keys.sorted() {
            guard let used = s.grams[key], used > 0 else { continue }
            let unit = p.ams.first { u in u.trays.contains { Filament.key(u.id,$0.id) == key } }
            let description: String
            if let unit, let t = trays[key] {
                description = unit.kind == .ht ? unit.displayName : "\(unit.displayName), bay \(t.id + 1)"
            } else {
                description = "Bay \(key)"
            }
            var available = previous?.bays.first(where: { $0.key == key })?.available
            if available == nil, let t = trays[key], t.occupied == true, s.matches(key,t) {
                if let roll = ui.rolls[key], roll.id == job.rolls[key], roll.matches(t) {
                    available = roll.grams
                } else if t.tagged == true, let grams = t.capacityGrams, let percent = t.remainPercent,
                          (0...100).contains(percent), (1...5000).contains(grams),
                          now - session.start <= 180, (p.percent ?? 0) <= 2 {
                    available = Double(grams * percent) / 100
                }
            }
            list.append(.init(key:key, name:description, required:used, available:available))
        }
        guard !list.isEmpty else { return nil }
        let short = list.filter { $0.shortage != nil }
        let status = !short.isEmpty ? "short" : list.contains(where: { $0.available == nil }) ? "unknown" : "enough"
        session.supply = SupplyCheck(bays:list, status:status, at:previous?.at ?? now)
        local = session
        guard !short.isEmpty else { return nil }
        let lines = short.compactMap { bay -> String? in
            guard let missing = bay.shortage, let left = bay.available else { return nil }
            return "\(bay.name) needs \(Int(ceil(bay.required))) g, about \(Int(left.rounded())) g left (\(missing) g short)."
        }
        let message = lines.prefix(3).joined(separator:" ") + (lines.count > 3 ? " Check \(lines.count - 3) more bays." : "")
        log(message)
        return PrinterEvent(kind:.filamentShortage, at:Date(timeIntervalSince1970:Double(now)),
                            jobName:job.name, detail:message, taskID:job.task)
    }

    /// A replacement can have exactly the same material and colour. Invalidate
    /// the affected assignment before another report can make it look identical.
    mutating func runout(_ p: PrinterSnapshot, session: LocalRun, at timestamp: Int) {
        guard let job = run, job.start == session.start, session.matches(p),
              let slots = session.request?.slots ?? p.filamentSlots?.map({ slot in
                  slot.map { Filament.key($0.ams,$0.tray) }
              }) else { return }
        let mapped = Set(slots.compactMap { $0 })
        let manual = mapped.intersection(job.rolls.keys)
        guard !manual.isEmpty else { return }
        now = timestamp
        run?.uncertain.formUnion(manual)
        // Tray removal, the purge and the pause may be minutes apart, with
        // intervening reports clearing the error. One split review covers the job.
        guard job.runoutReviewLogged != true else { return }
        run?.runoutReviewLogged = true
        guard mapped.count == 1, !slots.contains(nil), !session.changed,
              let key = manual.first, let roll = ui.rolls[key],
              roll.id == job.rolls[key], !job.uncertain.contains(key) else {
            log("Filament ran out · review the split between spools after printing",review:true)
            return
        }
        // Park the last recorded estimate for review. A pause cannot tell us
        // the exact weight on either side of a change, even with a valid slice.
        unload(key)
        log("Runout · check \(roll.name) in storage and enter the replacement balance", roll:roll.id, review:true)
    }
}

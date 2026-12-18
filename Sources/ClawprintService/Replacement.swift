import BambuKit
import Foundation

extension FilamentBook {
    struct Split: Codable, Equatable {
        let bay: String
        let event: String
        let layer: Int
        let original: String
        let remaining: Double
        var replacement: String?
    }

    /// Bind a measurement to a *paused* runout, never to a transient empty tray,
    /// percent complete, purge, or the time a user happened to open a form.
    /// The durable event log also supports an in-progress job after an upgrade.
    mutating func observeReplacement(_ p: PrinterSnapshot, source: FilamentSource?, events: [PrinterEvent]) {
        guard var job = run, let session = local, job.start == session.start,
              session.matches(p), let task = job.task, p.taskID == task, !session.changed,
              p.isPrinting || p.gcodeState == .finish else { return }
        let pauses = events.filter {
            $0.kind == .paused && $0.code == "runout" && $0.jobName == job.name && $0.taskID == task &&
            $0.at.timeIntervalSince1970 >= Double(job.start)
        }
        // A second runout makes a previously confirmed segment incomplete.
        if pauses.count > 1 || (job.split != nil && pauses.contains { $0.id != job.split?.event }) {
            run?.split = nil
            run?.splitInvalid = true
            return
        }
        guard job.splitInvalid != true, job.split == nil, p.isPrinting, ui.deduct,
              let event = pauses.first, let layer = event.layer, event.totalLayers == p.totalLayers,
              let current = p.layer, current >= layer, let count = p.totalLayers, count > 0, count <= 12000,
              (1...count).contains(layer), let q = session.request, q.layers == count,
              let s = source, s.trackingFree, s.start == job.start, s.grams.count == 1,
              let key = s.grams.keys.first, q.slots.contains(key), job.uncertain.contains(key),
              let original = job.rolls[key], ui.stored.contains(where: { $0.id == original }),
              let path = s.layerGrams?[key], path.count == count + 1, path.first == 0,
              let end = path.last, abs(end - (s.grams[key] ?? -1)) <= 0.001,
              path.allSatisfy({ $0.isFinite && $0 >= 0 }),
              zip(path, path.dropFirst()).allSatisfy({ $0 <= $1 }) else { return }
        let used = (path[layer - 1] + path[layer]) / 2
        job.split = Split(bay:key,event:event.id,layer:layer,original:original,remaining:end-used)
        run = job
    }

    mutating func applyBalance(_ edit: Filament.Edit, key: String, printer p: PrinterSnapshot) throws {
        guard let layer = edit.fromRunoutLayer else {
            if run?.split?.bay == key { run?.split?.replacement = nil }
            return
        }
        guard let job = run, let split = job.split, split.bay == key, split.layer == layer,
              ui.deduct, p.isPrinting, p.skippedObjects != true, let session = local, !session.changed,
              session.request == UsageRequest(p,start:job.start,ticket:session.request?.ticket), session.matches(p),
              let roll = ui.rolls[key], roll.id != split.original,
              let index = ui.stored.firstIndex(where: { $0.id == split.original }),
              let tray = p.bays[key], roll.matches(tray), tray.tagged == false else {
            throw InventoryConflict("The swap changed. Reopen the roll and check the weight.")
        }
        let old = ui.stored[index]
        if old.grams > 0 {
            ui.stored[index].grams = 0
            log("Runout · \(old.name) empty at layer \(layer)",roll:old.id,delta:-old.grams)
        }
        for i in ui.history.indices where ui.history[i].review &&
            ui.history[i].date.timeIntervalSince1970 >= Double(job.start) {
            let row = ui.history[i]
            if row.note == "Filament ran out · review the split between spools after printing" ||
                (row.roll == old.id && (row.note == "\(old.name) moved to storage" || row.note.hasPrefix("Runout · check "))) {
                ui.history[i].review = false
            }
        }
        run?.split?.replacement = roll.id
        log("Replacement · \(roll.name) from layer \(layer) · ≈\(Int(split.remaining.rounded())) g expected",roll:roll.id)
    }

    /// The unchanged receipt, assignment and final mapping are all required.
    func replacementDebit(_ job: Run, key: String, roll: Filament.Roll, source: FilamentSource) -> Double? {
        guard let split = job.split, split.bay == key, split.replacement == roll.id,
              split.original != roll.id, job.splitInvalid != true, job.uncertain.contains(key),
              let session = local, !session.changed, session.start == job.start,
              let path = source.layerGrams?[key], let last = path.last, source.grams.count == 1,
              split.layer > 0, split.layer < path.count, path.count-1 == session.request?.layers,
              abs(last - (source.grams[key] ?? -1)) <= 0.001,
              abs(last - (path[split.layer-1]+path[split.layer])/2 - split.remaining) < 0.001
        else { return nil }
        return split.remaining
    }
}

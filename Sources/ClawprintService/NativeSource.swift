import BambuKit
import Foundation

/// Join an optional, job-specific print file estimate to the live tray assignments.
/// A changed, incomplete or ambiguous mapping cannot produce a debit.
struct UsageTicket: Codable, Equatable, Sendable {
    let printer: String
    let generation: String
    var requestID = UUID().uuidString.lowercased()
}

struct UsageRequest: Codable, Equatable, Sendable {
    let start: Int
    let task: String
    let job: String
    let plate: Int
    let slots: [String?]
    var layers: Int?
    var ticket: UsageTicket?

    init?(_ p: PrinterSnapshot, start: Int, ticket: UsageTicket? = nil) {
        self.ticket = ticket
        guard start > 0, let task = p.taskID, let job = p.jobName, !job.isEmpty,
              let plate = p.plateIndex, let slots = p.filamentSlots, !slots.isEmpty else { return nil }
        self.start = start
        self.task = task
        self.job = job
        self.plate = plate
        self.layers = p.totalLayers.flatMap { $0 > 0 ? $0 : nil }
        self.slots = slots.map { slot in slot.map { Filament.key($0.ams,$0.tray) } }
    }
}

struct UsageResult: Codable, Sendable {
    var request: UsageRequest
    let grams: [String:Double]
    let total: Double
    let at: Int
    var layerGrams: [String:[Double]]?

    func matches(_ q: UsageRequest, now: Int) -> Bool {
        request == q && at >= q.start && at <= now && total.isFinite && total > 0 &&
        total <= 50000 && grams.keys.allSatisfy { q.slots.contains($0) } &&
        grams.values.allSatisfy { $0.isFinite && $0 >= 0 } &&
        abs(grams.values.reduce(0,+) - total) <= 0.1
    }
}

struct LocalRun: Codable, Equatable, Sendable {
    var start: Int
    var job: String
    var task: String?
    var request: UsageRequest?
    var changed = false
    var finished = false
    var doorClosed = false
    var pickedUp = false
    var supply: SupplyCheck?
    var wasOut: Bool?

    func matches(_ p: PrinterSnapshot) -> Bool {
        job == p.jobName && task == p.taskID
    }
}

extension FilamentBook {
    mutating func standalone(_ p: PrinterSnapshot, now: Int, controls: Bool,
                             usage: Bool, result: UsageResult?, owner: PrinterRecord? = nil) -> FilamentSource {
        let active = p.isPrinting || p.gcodeState == .finish
        if !active || p.jobName == nil {
            local = nil
        } else if local?.matches(p) != true || (p.isPrinting && local?.finished == true) {
            local = LocalRun(start: now, job: p.jobName ?? "", task: p.taskID,
                             request: nil)
        }
        if var current = local {
            if p.isPrinting && usage {
                let ticket = current.request?.ticket ?? owner.map { UsageTicket(printer: $0.id, generation: $0.generation) }
                let request = UsageRequest(p, start: current.start, ticket: ticket)
                if current.request == nil { current.request = request }
                if var first = current.request, first != request {
                    if first.layers == nil { first.layers = request?.layers }
                    if first == request { current.request = first } else { current.changed = true }
                }
            }
            if p.skippedObjects == true { current.changed = true }
            if p.isPrinting {
                if current.wasOut == false && p.reportedRunout {
                    runout(p,session:current,at:now)
                }
                current.wasOut = p.reportedRunout
            }
            if current.changed { current.supply = nil }
            if p.gcodeState == .finish {
                if p.doorOpen == false { current.doorClosed = true }
                if current.finished && current.doorClosed && p.doorOpen == true { current.pickedUp = true }
                current.finished = true
            }
            local = current
        }
        var allowed: UsageResult?
        if usage, let current = local, let q = current.request, !current.changed,
           q == UsageRequest(p, start: current.start, ticket: q.ticket),
           owner == nil || (q.ticket?.printer == owner?.id && q.ticket?.generation == owner?.generation),
           let result, result.matches(q, now: now) {
            allowed = result
        }
        return FilamentSource(at:now, start:local?.start ?? 0, job:p.jobName ?? "",
            phase:p.gcodeState.raw.lowercased(), grams:allowed?.grams ?? [:], weightAt:allowed?.at ?? 0,
            trays:approvedMaterials(p), trackingFree:true, dryingFree:controls, total:allowed?.total ?? 0,
            pickedUp:local?.pickedUp,layerGrams:allowed?.layerGrams)
    }

    func approvedMaterials(_ p: PrinterSnapshot) -> [String:FilamentSource.Material] {
        var result = Self.materials(p)
        for (key,roll) in ui.rolls {
            guard let tray = p.bays[key], tray.tagged == false, roll.matches(tray),
                  let preset = dryingApprovals?[roll.id], preset.type == roll.type, preset.color == roll.color,
                  (45...85).contains(preset.temperature), (1...24).contains(preset.hours) else { continue }
            result[key] = preset
        }
        return result
    }

    static func materials(_ p: PrinterSnapshot) -> [String:FilamentSource.Material] {
        p.bays.compactMapValues { tray in
            guard tray.occupied == true, let type = tray.type, let color = tray.color else { return nil }
            // Negative sentinel prevents fallback to guessed drying settings.
            let verified = tray.tagged == true && (45...85).contains(tray.dryingDegrees ?? 0)
                && (1...24).contains(tray.dryingHours ?? 0)
            return .init(type:type, color:color.uppercased(), temperature:verified ? tray.dryingDegrees! : -1,
                         hours:verified ? tray.dryingHours! : -1)
        }
    }
}

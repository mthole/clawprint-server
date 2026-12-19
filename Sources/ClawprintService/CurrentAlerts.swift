import BambuKit
import Foundation

/// Acknowledgement belongs to one continuous report. It never mutates the
/// printer, event log, push delivery or an operator's ability to see a fault.
struct CurrentAlerts: Sendable {
    typealias Alert = ClawprintAPI.PrinterAlert
    private(set) var list: [Alert] = []

    mutating func observe(_ p: PrinterSnapshot, now: Date, reset: Bool) {
        let before = reset ? [] : list
        var next = [Alert]()
        func add(_ code: String, _ source: String, _ message: String, _ level: Alert.Level) {
            guard !next.contains(where: { $0.code == code }) else { return }
            if let existing = before.first(where: { $0.code == code && $0.level == level }) {
                next.append(existing)
            } else {
                next.append(.init(code:code,source:source,message:message,level:level,
                                  since:Int(now.timeIntervalSince1970)))
            }
        }
        if let e = p.printError {
            add(e.id,"Print",e.text ?? "Check the message on the printer.",.error)
        }
        if p.isPrintingWithoutFilament {
            add("NO_FILAMENT","Extruder","The printer is moving without filament. Check the feed.",.error)
        }
        // Prefer a message with instructions over an untranslated code at
        // the same severity. Keep every distinct report in the details list.
        let entries = p.hms.sorted {
            if $0.severity != $1.severity { return $0.severity > $1.severity }
            if ($0.text == nil) != ($1.text == nil) { return $0.text != nil }
            return $0.id < $1.id
        }
        for e in entries {
            let level: Alert.Level = switch e.severity {
            case .fatal, .serious: .error
            case .info: .info
            default: .warning
            }
            let source = e.module == "unknown" ? "Printer" : e.module.prefix(1).uppercased() + e.module.dropFirst()
            add(e.id,source,e.text ?? "HMS \(e.id) · No description available.",level)
        }
        list = next
    }

    mutating func set(_ change: ClawprintAPI.AlertChange) throws {
        guard let index = list.firstIndex(where: { $0.id == change.id }) else {
            throw InventoryConflict("This alert has cleared or changed. Refresh the list.")
        }
        list[index].dismissed = change.dismissed
    }
}

/// A browser form can outlive a job, spool or drying cycle. Issue a new,
/// unguessable version when a relevant state changes, even if it changes back.
/// Reports of progress, ambient temperature and humidity don't interrupt edits.
struct ControlState: Equatable, Sendable {
    struct Bay: Equatable {
        let slot: Int
        let occupied: Bool?
        let tagged: Bool?
        let profile: String?
        let material: String?
        let color: String?
        let variant: String?
        let measured: Bool
    }
    struct Unit: Equatable {
        let id: Int
        let canDry: Bool
        let drying: Bool
        let target: Int?
        let hours: Int?
        let bays: [Bay]
    }
    let phase: String
    let task: String?
    let name: String?
    let lamp: Bool?
    let units: [Unit]

    init(_ p: PrinterSnapshot) {
        phase = p.gcodeState.raw
        task = p.taskID
        name = p.jobName
        lamp = p.chamberLightOn
        units = p.ams.map { u in
            Unit(id:u.id,canDry:u.supportsDrying == true,drying:u.drying != nil,target:u.drying?.temperature,hours:u.drying?.hours,
                 bays:u.trays.map { t in
                    Bay(slot:t.id,occupied:t.occupied,tagged:t.tagged,profile:t.profileID,
                        material:t.type,color:t.color,variant:t.variantID,measured:t.remainPercent != nil)
                 })
        }
    }
}

import Foundation
import BambuKit

/// Deliberate allowlist. Do not serialize the phone's API status for a web viewer.
/// No history, filenames, identifiers, access URLs or inventory of unloaded rolls.
struct ViewerStatus: Encodable {
    let name: String
    let online: Bool
    let lastReport: Int?
    let camera: Bool
    let supply: SupplyCheck?
    let printer: Print?

    struct Print: Encodable {
        let state: String
        let job: String?
        let stage: String?
        let issue: String?
        let percent: Int?
        let layer: Int?
        let totalLayers: Int?
        let minutes: Int?
        let left: Temperature?
        let right: Temperature?
        let bed: Temperature?
        let chamber: Temperature?
        let speed: Int?
        let doorOpen: Bool?
        let units: [Unit]
    }

    struct Unit: Encodable {
        let name: String
        let single: Bool
        let humidity: Int?
        let temperature: Double?
        let drying: AMSUnit.Drying?
        let trays: [Spool]
    }

    struct Spool: Encodable {
        let slot: Int
        let empty: Bool
        let loaded: Bool
        let material: String?
        let detail: String?
        let color: String?
        let percent: Int?
        let estimate: Bool
        let grams: Double?
    }

    init(_ api: HTTPAPI) async {
        name = api.name
        camera = api.camera != nil
        let last = await api.monitor.lastReportAt
        lastReport = last.map { Int($0.timeIntervalSince1970) }
        online = last.map { (-5..<120).contains(Date.now.timeIntervalSince($0)) } ?? false
        guard online, let p = await api.monitor.snapshot else { printer = nil; supply = nil; return }
        supply = p.isPrinting ? await api.filament?.supply : nil
        let inventory = await api.filament?.view
        let pickedUp = p.gcodeState == .finish ? await api.filament?.collected(p) == true : false
        let idle = pickedUp || p.gcodeState == .idle
        let active = p.activeExtruder?.source
        let units = p.ams.map { unit in
            let bays = unit.trays.map { tray in
                let roll = inventory?.rolls[Filament.key(unit.id, tray.id)].flatMap { $0.matches(tray) ? $0 : nil }
                let label = roll?.name ?? tray.variant.map { "\($0.color) \($0.material)" } ?? tray.profileName
                return Spool(slot: tray.id + 1, empty: tray.isEmpty,
                    loaded: !tray.isEmpty && active == TraySlot(ams: unit.id, tray: tray.id),
                    material: tray.type, detail: tray.isEmpty ? nil : label, color: tray.color,
                    percent: tray.remainPercent ?? roll?.percent, estimate: roll != nil, grams: roll?.grams)
            }
            return Unit(name: api.unitNames[String(unit.id)] ?? unit.displayName, single: unit.kind == .ht, humidity: unit.humidityPercent,
                        temperature: unit.temperature, drying: unit.drying, trays: bays)
        }
        let warning = p.printError.map { $0.text ?? "Printer error \($0.id)" }
            ?? p.hms.first(where: { $0.severity == .serious || $0.severity == .fatal }).map { $0.text ?? "Check \($0.module)" }
        printer = Print(state: idle ? "IDLE" : p.gcodeState.raw, job: idle ? nil : p.jobName,
            stage: p.isPrinting ? p.stage?.name : nil, issue: idle ? nil : warning,
            percent: idle ? nil : p.percent, layer: idle ? nil : p.layer, totalLayers: idle ? nil : p.totalLayers,
            minutes: p.isPrinting ? p.remainingMinutes : nil,
            left: p.extruders.first(where: { $0.id == 1 })?.temperature,
            right: p.extruders.first(where: { $0.id == 0 })?.temperature, bed: p.bed, chamber: p.chamber,
            speed: p.isPrinting ? p.speedLevel : nil, doorOpen: p.doorOpen, units: units)
    }
}

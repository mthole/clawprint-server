import Foundation
import BambuKit

/// Deliberate allowlist. Do not serialize the phone's API status for a web viewer.
/// No history, filenames, identifiers, access URLs or inventory of unloaded rolls.
struct ViewerStatus: Encodable {
    let name: String
    let printerID: String?
    let target: String?
    let online: Bool
    let lastReport: Int?
    let camera: Bool
    let framesOnly: Bool
    let supply: SupplyCheck?
    let printer: Print?
    let access: String
    let alerts: [ClawprintAPI.PrinterAlert]
    let fresh: Bool
    let editor: Editor?

    struct Editor: Encodable {
        let version: UUID
        let controls: Bool
        let light: Bool?
        let revision: Int?
        let replacement: Filament.Replacement?
        let profiles: [Profile]
    }
    struct Profile: Encodable {
        let code: String
        let name: String
    }
    struct Saved: Encodable {
        let id: String
        let name: String
        let grams: Double
    }
    struct Editable: Encodable {
        let track: Bool
        let name: String?
        let capacity: Int?
        let profile: String?
        let stored: [Saved]
    }

    struct Print: Encodable {
        let state: String
        let job: String?
        let stage: String?
        let issue: String?
        let percent: Int?
        let firstLayerChecked: Bool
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
        let number: Int?
        let humidity: Int?
        let humidityLevel: Int?
        let canDry: Bool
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
        let edit: Editable?
    }

    init(_ api: HTTPAPI, role: Viewers.Role = .viewer, permit: PrinterPermit? = nil) async {
        access = role.rawValue
        name = api.name
        camera = api.camera != nil
        framesOnly = api.camera?.framesOnly == true
        let report = await api.monitor.report
        printerID = permit?.scope.id
        target = permit?.edit == true ? permit?.target(version: report.version) : nil
        lastReport = report.last.map { Int($0.timeIntervalSince1970) }
        online = report.recent(at:.now,within:120)
        fresh = report.recent(at:.now,within:12)
        alerts = report.alerts
        guard online, let p = report.printer else { printer = nil; supply = nil; editor = nil; return }
        supply = p.isPrinting ? await api.filament?.supply : nil
        let inventory = await api.filament?.view
        let edit = role == .editor && fresh
        let profiles = edit && api.commandsEnabled && [.idle,.finish].contains(p.gcodeState)
            ? MaterialProfile.all.filter(\.selectable).map { Profile(code:$0.id,name:$0.name) } : []
        editor = edit ? Editor(version:report.version,controls:api.commandsEnabled,light:p.chamberLightOn,
                               revision:inventory?.revision,replacement:inventory?.replacement,profiles:profiles) : nil
        let pickedUp = p.gcodeState == .finish ? await api.filament?.collected(p) == true : false
        let idle = pickedUp || p.gcodeState == .idle
        let active = p.activeExtruder?.source
        let units = p.ams.map { unit in
            let bays = unit.trays.map { tray in
                let roll = inventory?.rolls[Filament.key(unit.id, tray.id)].flatMap { $0.matches(tray) ? $0 : nil }
                let label = roll?.name ?? tray.variant.map { "\($0.color) \($0.material)" } ?? tray.profileName
                let options: Editable?
                if edit, let inventory, tray.canConfigure {
                    let matches = inventory.stored.filter { $0.matches(tray) && $0.grams > 0 }
                    options = Editable(track:inventory.trackingReady && tray.type != nil && tray.color != nil,
                                       name:roll?.name,capacity:roll?.capacity,profile:tray.profileID,
                                       stored:matches.map { Saved(id:$0.id,name:$0.name,grams:$0.grams) })
                } else { options = nil }
                return Spool(slot: tray.id + 1, empty: tray.isEmpty,
                    loaded: !tray.isEmpty && active == TraySlot(ams: unit.id, tray: tray.id),
                    material: tray.type, detail: tray.isEmpty ? nil : label, color: tray.color,
                    percent: tray.remainPercent ?? roll?.percent, estimate: roll != nil, grams: roll?.grams, edit:options)
            }
            return Unit(name: api.unitNames[String(unit.id)] ?? unit.displayName, single: unit.kind == .ht, number:edit ? unit.id : nil,
                        humidity: unit.humidityPercent, humidityLevel: unit.humidityIndex, canDry: unit.supportsDrying == true,
                        temperature: unit.temperature, drying: unit.drying, trays: bays)
        }
        let warning = p.printError.map { $0.text ?? "Printer error \($0.id)" }
            ?? p.hms.first(where: { $0.severity == .serious || $0.severity == .fatal }).map { $0.text ?? "Check \($0.module)" }
        printer = Print(state: idle ? "IDLE" : p.gcodeState.raw, job: idle ? nil : p.jobName.map(PrintName.display),
            stage: p.isPrinting ? p.stage?.name : nil, issue: idle ? nil : warning,
            percent: idle ? nil : p.percent, firstLayerChecked: report.firstLayerChecked, layer: idle ? nil : p.layer, totalLayers: idle ? nil : p.totalLayers,
            minutes: p.isPrinting ? p.remainingMinutes : nil,
            left: p.extruders.first(where: { $0.id == 1 })?.temperature,
            right: p.extruders.first(where: { $0.id == 0 })?.temperature, bed: p.bed, chamber: p.chamber,
            speed: p.isPrinting ? p.speedLevel : nil, doorOpen: p.doorOpen, units: units)
    }
}

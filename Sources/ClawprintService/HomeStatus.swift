import BambuKit
import Foundation

/// A separate, versioned read model for Home Assistant. No print file names,
/// internal roll IDs, camera URLs, event details, pairing data or action tokens.
struct HomeStatus: Encodable {
    struct Spool: Encodable {
        let key: String
        let number: Int
        let occupied: Bool?
        let active: Bool
        let material: String?
        let color: String?
        let source: String
        let percent: Int?
        let grams: Double?
        let capacity: Int?
    }

    struct Unit: Encodable {
        let id: Int
        let name: String
        let humidity: Int?
        let humidityLevel: Int?
        let canDry: Bool
        let temperature: Double?
        let drying: AMSUnit.Drying?
        let reason: String?
        let spools: [Spool]
    }

    struct Event: Encodable {
        let id: String
        let at: Int
        let type: String
        init(_ event: PrinterEvent) {
            id = Pairing.digest(event.id)
            at = Int(event.at.timeIntervalSince1970)
            type = event.kind == .paused && event.code == "runout" ? "filamentRunout" : event.kind.rawValue
        }
    }

    struct Policy: Encodable {
        let enabled: Bool
        let threshold: Int
        let units: [Int]
        let holds: [Int]
        let deduct: Bool
        let synced: Int
    }

    let schema = 1
    let instance: String
    let printerID: String?
    let name: String
    let online: Bool
    let lastReport: Int?
    let camera: Bool
    let framesOnly: Bool
    let phase: String?
    let percent: Int?
    let pickedUp: Bool?
    let units: [Unit]
    let policy: Policy?
    let supply: SupplyCheck?
    let events: [Event]

    init(_ api: HTTPAPI, instance: String, printerID: String? = nil) async throws {
        self.printerID = printerID
        self.instance = instance
        name = api.name
        camera = api.camera != nil
        framesOnly = api.camera?.framesOnly == true
        events = try await api.eventLog.recent().map(Event.init)
        let last = await api.monitor.lastReportAt
        lastReport = last.map { Int($0.timeIntervalSince1970) }
        guard await api.monitor.ready, let last, (-5..<120).contains(Date.now.timeIntervalSince(last)),
              let p = await api.monitor.snapshot else {
            online = false
            phase = nil
            percent = nil
            pickedUp = nil
            policy = nil
            supply = nil
            units = []
            return
        }
        online = true
        let inventory = await api.filament?.view
        let collected = p.gcodeState == .finish ? await api.filament?.collected(p) == true : false
        pickedUp = collected
        phase = collected ? "IDLE" : p.gcodeState.raw
        percent = p.isPrinting ? p.percent : nil
        supply = p.isPrinting ? await api.filament?.supply : nil
        let current = p.activeExtruder?.source
        let fresh = Date.now.timeIntervalSince(last) < 55 && inventory?.sourceFresh == true
        if let f = inventory, fresh {
            policy = .init(enabled:f.dryingReady && f.autoDry, threshold:f.threshold, units:f.units,
                           holds:f.holds, deduct:f.trackingReady && f.deduct,
                           synced:Int(last.timeIntervalSince1970))
        } else { policy = nil }
        units = p.ams.map { unit in
            let spools = unit.trays.map { t -> Spool in
                let key = Filament.key(unit.id, t.id)
                let roll = inventory?.rolls[key].flatMap { fresh && inventory?.trackingReady == true && $0.matches(t) ? $0 : nil }
                let present = t.occupied == true
                let percent = present ? t.remainPercent ?? roll?.percent : nil
                let capacity = present ? roll?.capacity ?? t.capacityGrams : nil
                let grams = roll?.grams ?? capacity.flatMap { c in percent.map { Double(c * $0) / 100 } }
                return .init(key:key, number:t.id+1, occupied:t.occupied,
                             active:present && current == TraySlot(ams:unit.id,tray:t.id),
                             material:present ? t.type : nil, color:present ? t.color : nil,
                             source:roll != nil ? "manual" : percent != nil ? "printer" : "unknown",
                             percent:percent, grams:grams, capacity:capacity)
            }
            return Unit(id:unit.id, name:api.unitNames[String(unit.id)] ?? unit.displayName,
                        humidity:unit.humidityPercent, humidityLevel:unit.humidityIndex,
                        canDry:unit.supportsDrying == true, temperature:unit.temperature,
                        drying:unit.drying, reason:fresh ? inventory?.reasons[String(unit.id)] : nil, spools:spools)
        }
    }
}

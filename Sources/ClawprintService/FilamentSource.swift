import BambuKit
import Foundation

/// Timestamped input from native printer reports or an existing local bridge.
struct FilamentSource: Codable, Sendable {
    struct Material: Codable, Sendable, Equatable {
        var type: String
        var color: String
        var temperature: Int
        var hours: Int
    }
    var at: Int
    var start: Int
    var job: String
    var phase: String
    var grams: [String: Double]
    var weightAt: Int
    var trays: [String: Material]
    var trackingFree: Bool
    var dryingFree: Bool
    var total: Double
    var pickedUp: Bool? = nil
    var layerGrams: [String:[Double]]? = nil

    func collected(_ p: PrinterSnapshot, at now: Int) -> Bool {
        isFresh(now) && pickedUp == true && start > 0 && phase == "finish" &&
            p.gcodeState == .finish && !job.isEmpty && job == p.jobName
    }

    func isFresh(_ now: Int) -> Bool { (0...55).contains(now - at) }

    func matches(_ key: String, _ tray: Tray) -> Bool {
        guard let observed = trays[key] else { return false }
        return observed.type == tray.type && observed.color == tray.color?.uppercased()
    }

    /// Only the legacy bridge can request a material fallback. Native mode
    /// marks missing drying instructions as unverified.
    func plan(_ unit: AMSUnit) -> (temperature: Int, hours: Int)? {
        let profiles = ["PLA":55, "PLA-CF":55, "PVA":50, "TPU":55, "PETG":65, "PETG-HF":65,
                        "PETG-CF":65, "HIPS":65, "ABS":80, "ASA":80, "PC":80, "PET-CF":80,
                        "PA":80, "PA-CF":80, "PAHT-CF":80, "PA6-CF":80]
        let count = unit.kind == .ht ? 1 : 4
        guard unit.trays.map(\.id).sorted() == Array(0..<count) else { return nil }
        var temperature = unit.kind.dryingTemperatures.upperBound
        var hours = 0
        var any = false
        for tray in unit.trays {
            let key = Filament.key(unit.id, tray.id)
            guard let occupied = tray.occupied else { return nil }
            if !occupied {
                guard trays[key] == nil else { return nil }
                continue
            }
            guard matches(key, tray), let m = trays[key], !m.type.isEmpty, m.temperature >= 0,
                  let t = m.temperature > 0 ? m.temperature : profiles[m.type.uppercased()],
                  (45...85).contains(t), (0...24).contains(m.hours) else { return nil }
            temperature = min(t, temperature)
            hours = max(hours, m.hours)
            any = true
        }
        return any ? (temperature, hours > 0 ? hours : 8) : nil
    }
}

extension PrinterSnapshot {
    var bays: [String: Tray] {
        var result: [String: Tray] = [:]
        for unit in ams {
            for tray in unit.trays { result[Filament.key(unit.id, tray.id)] = tray }
        }
        return result
    }
}

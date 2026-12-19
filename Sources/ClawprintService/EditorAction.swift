import BambuKit
import Foundation

/// The dashboard cannot submit a PrinterCommand, an automation policy, or
/// arbitrary Filament.Edit. All physical actions start with a server preview.
struct EditorAction: Decodable, Sendable {
    enum Operation: String, Decodable, Sendable {
        case pause, resume, stop, light, startDrying, stopDrying
        case save, replace, unload, load, material
    }

    let operation: Operation
    let version: UUID
    let revision: Int?
    let unit: Int?
    let slot: Int?
    let temperature: Int?
    let hours: Int?
    let on: Bool?
    let name: String?
    let capacity: Int?
    let grams: Double?
    let stored: String?
    let profile: String?
    let color: String?
    let fromRunoutLayer: Int?

    struct Prompt: Encodable, Equatable, Sendable {
        let title: String
        let detail: String
        let confirm: String
        let destructive: Bool

        init(_ title: String, _ detail: String, _ confirm: String, destructive: Bool = false) {
            self.title = title
            self.detail = detail
            self.confirm = confirm
            self.destructive = destructive
        }
    }

    enum Effect: Sendable {
        case command(PrinterCommand)
        case inventory(Filament.Edit)
    }

    struct Plan: Sendable {
        let prompt: Prompt
        let effect: Effect
        let printer: PrinterSnapshot
    }

    func plan(_ api: HTTPAPI) async throws -> Plan {
        let report = await api.monitor.report
        let changed = InventoryConflict("Status changed. Reopen the control and try again.")
        guard report.version == version, report.recent(at:.now,within:12), let p = report.printer else { throw changed }
        let job = p.jobName.map(PrintName.display) ?? "the current print"
        func command(_ command: PrinterCommand, _ prompt: Prompt) throws -> Plan {
            guard api.commandsEnabled else { throw InventoryConflict("Printer controls are disabled on this server.") }
            if let reason = HTTPAPI.refusal(for:command,printer:p,alertTask:nil) { throw InventoryConflict(reason) }
            _ = try command.payload(sequenceID:"0")
            return Plan(prompt:prompt,effect:.command(command),printer:p)
        }

        switch operation {
        case .pause:
            return try command(.pause,.init("Pause printing?",job,"Pause print"))
        case .resume:
            return try command(.resume,.init("Resume printing?","\(job). Check that the printer is ready to move.","Resume print"))
        case .stop:
            return try command(.stop,.init("Stop this print?","\(job) will end. You won’t be able to resume it.","Stop print",destructive:true))
        case .light:
            guard let on, let current = p.chamberLightOn, current != on else { throw changed }
            let mode = on ? "on" : "off"
            return try command(.chamberLight(on:on),.init("Turn the chamber light \(mode)?",
                on ? "This lights the print bed." : "The camera may be harder to see.","Turn \(mode)"))
        default: break
        }
        guard let id = unit, let u = p.ams.first(where: { $0.id == id }) else { throw changed }
        let label = api.unitNames[String(id)] ?? u.displayName
        if operation == .stopDrying {
            guard u.drying != nil else { throw changed }
            return try command(.stopDrying(ams:id),.init("Stop drying in \(label)?",
                "The print will continue. Automatic drying for this unit will be on hold until you release it in the app.",
                "Stop drying",destructive:true))
        }
        if operation == .startDrying {
            guard u.supportsDrying == true, u.drying == nil, let temperature, let hours, u.kind.dryingTemperatures.contains(temperature),
                  (1...24).contains(hours), u.trays.contains(where: { $0.occupied == true }) else {
                throw InventoryConflict("Check the loaded spools, temperature and drying time.")
            }
            let materials = u.trays.filter { !$0.isEmpty }.map { $0.type ?? "Unknown" }.joined(separator:", ")
            let prompt = Prompt("Heat \(label) to \(temperature) °C?",
                "Dry for \(hours) h. Check that every roll and spool can tolerate this temperature. Loaded materials include \(materials).",
                "Start drying")
            return try command(.startDrying(ams:id,temperature:temperature,hours:hours),prompt)
        }
        guard let slot, let tray = u.trays.first(where: { $0.id+1 == slot }), tray.canConfigure,
              let inventory = await api.filament?.view, inventory.revision == revision else {
            throw InventoryConflict("Check the roll. It changed, is tagged, or reports its own balance.")
        }
        let key = Filament.key(id,tray.id)
        let location = u.kind == .ht ? label : "\(label) · Slot \(slot)"
        if operation == .material {
            guard let profile, let selected = MaterialProfile.find(profile), selected.selectable || tray.profileID == profile,
                  let color, color.utf8.count == 6 else { throw InventoryConflict("Choose a filament profile and color.") }
            let change = MaterialChange(unit:id,tray:tray,profile:profile,color:color.uppercased()+"FF")
            return try command(.setMaterial(change),.init("Update \(location) on the printer?",
                "\(selected.name) · #\(color.uppercased()). Check the material and color against the spool.","Send to printer"))
        }
        guard inventory.trackingReady, let material = tray.type, !material.isEmpty, let hex = tray.color?.uppercased(), !hex.isEmpty else {
            throw InventoryConflict("A fresh inventory, material and color are required before tracking.")
        }
        let prior = inventory.rolls[key]
        if let prior, !prior.matches(tray) { throw changed }
        var edit = Filament.Edit(.save, revision:inventory.revision)
        edit.bay = key
        edit.material = material
        edit.color = hex
        edit.id = prior?.id
        let prompt: Prompt
        switch operation {
        case .unload:
            guard let prior else { throw changed }
            edit.action = .unload
            prompt = .init("Move \(prior.name) to storage?","This removes the balance from \(location). The printer won’t move the filament.","Move to storage",destructive:true)
        case .load, .save, .replace:
            var note = ""
            if let layer = fromRunoutLayer {
                guard let swap = inventory.replacement, swap.bay == key, swap.layer == layer else { throw changed }
                guard !swap.applied || operation == .save else {
                    throw InventoryConflict("This runout already has a replacement. Review the next swap separately.")
                }
                edit.fromRunoutLayer = layer
                note = " Mark the old roll empty and deduct about \(Int(swap.remaining.rounded())) g from this roll when the job finishes."
            } else if p.isPrinting {
                note = " This balance won’t be charged for the current job."
            }
            if operation == .load {
                guard let saved = inventory.stored.first(where: { $0.id == stored && $0.matches(tray) && $0.grams > 0 }) else { throw changed }
                edit.action = .load
                edit.id = saved.id
                prompt = .init("Assign \(saved.name)?","\(location) · \(Int(saved.grams.rounded())) g left. Any current roll moves to storage."+note,"Assign roll")
            } else {
                let replace = operation == .replace
                guard !replace || prior != nil, let name = name?.trimmingCharacters(in:.whitespacesAndNewlines),
                      (1...50).contains(name.count), !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
                      let capacity, (1...5000).contains(capacity), let grams, grams.isFinite, (0...Double(capacity)).contains(grams)
                else { throw InventoryConflict("Enter a name, net capacity and remaining weight within that capacity.") }
                edit.name = name
                edit.capacity = capacity
                edit.grams = grams
                edit.action = replace ? .replace : .save
                let amount = String(format:"%.2f",grams)
                let description = "\(location) · \(name) · \(amount) g of \(capacity) g."
                prompt = .init(replace ? "Replace this roll?" : "Save this balance?",
                    description + (replace ? " The old roll moves to storage." : "") + note,
                    replace ? "Replace roll" : "Save balance")
            }
        default: throw changed
        }
        return Plan(prompt:prompt,effect:.inventory(edit),printer:p)
    }
}

extension HTTPAPI {
    /// Acknowledgement of transmission is different from a device report.
    func applyEditor(_ action: EditorAction, checked prompt: EditorAction.Prompt, authorization: PrinterAuthorization = .init()) async throws -> Bool {
        var authorization = authorization
        try authorization.requireCurrent()
        if let expected = authorization.version, expected != action.version {
            throw InventoryConflict("Printer status changed. Review the action again.")
        }
        let plan = try await action.plan(self)
        guard prompt == plan.prompt else { throw InventoryConflict("The details changed. Check again.") }
        switch plan.effect {
        case .inventory(let change):
            guard let filament else { throw InventoryConflict("Inventory unavailable.") }
            authorization.lease = try await monitor.checkVersion(action.version,reserve:false)
            try await filament.edit(change,plan.printer,authorization:authorization)
            return false
        case .command(let command):
            authorization.lease = try await monitor.checkVersion(action.version,reserve:true)
            if case let .setMaterial(change) = command {
                guard let filament else { throw InventoryConflict("Inventory unavailable.") }
                try await filament.beginMaterial(change, revision:action.revision,authorization:authorization)
            }
            if case let .stopDrying(id) = command { try await filament?.manualStop(id,authorization:authorization) }
            try await transmit(command,authorization:authorization)
            return true
        }
    }
}

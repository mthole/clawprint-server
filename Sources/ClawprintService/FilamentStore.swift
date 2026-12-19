import BambuKit
import Foundation

struct InventoryConflict: Error, CustomStringConvertible {
    var description: String
    init(_ message: String) { description = message }
}

extension FilamentBook {
    mutating func edit(_ e: Filament.Edit, _ p: PrinterSnapshot) throws {
        guard ui.revision == e.revision else { throw InventoryConflict("The inventory changed. Reopen this setting and try again.") }
        if e.action == .drying || e.action == .resume {
            guard ui.dryingReady else { throw InventoryConflict("Automatic drying is unavailable.") }
        } else if e.action != .reviewed && e.action != .cancelProfile {
            guard ui.trackingReady else { throw InventoryConflict("Waiting for a fresh inventory report.") }
        }
        switch e.action {
        case .queueProfile:
            guard let job = run, p.isPrinting, job.start == e.runStart, job.name == p.jobName,
                  let key = e.bay, let roll = ui.rolls[key], roll.id == e.id, job.rolls[key] == roll.id,
                  let unit = p.ams.first(where: { u in u.trays.contains { Filament.key(u.id,$0.id) == key } }),
                  let t = p.bays[key], t.canConfigure, roll.matches(t), t.color == e.color,
                  let profile = MaterialProfile.find(e.material), profile.selectable, profile.type == t.type,
                  profile.id != t.profileID, pendingMaterial == nil, ui.queuedProfile == nil else {
                throw InventoryConflict("Check the print, spool and profile before scheduling.")
            }
            let change = MaterialChange(unit:unit.id, tray:t, profile:profile.id, color:roll.color)
            _ = try PrinterCommand.setMaterial(change).payload(sequenceID:"0")
            ui.queuedProfile = .init(start:job.start, rollID:roll.id, change:change)
            log("Queued \(profile.name) after \(job.name)",roll:roll.id)
        case .cancelProfile:
            guard ui.queuedProfile != nil else { throw InventoryConflict("No scheduled change.") }
            ui.queuedProfile = nil
            log("Canceled scheduled profile change")
        case .deduct:
            guard let on = e.enabled else { throw InventoryConflict("Select a tracking mode.") }
            ui.deduct = on
            if !on {
                run?.uncertain.formUnion(ui.rolls.keys)
                run?.split = nil
                run?.splitInvalid = true
            }
            log(on ? "Print deductions enabled" : "Print deductions paused")
        case .drying:
            guard let on = e.enabled, let limit = e.threshold, (10...60).contains(limit), let units = e.units,
                  Set(units).isSubset(of: Set(p.ams.map(\.id))) else { throw InventoryConflict("Check the threshold and connected units.") }
            ui.autoDry = on
            ui.threshold = limit
            ui.units = units
            for key in Array(cycles.keys) { cycles[key]?.above = nil }
            log(on ? "Auto-dry above \(limit)% humidity" : "Auto-dry disabled")
        case .resume:
            guard let key = e.id, let id = Int(key), ui.holds.contains(id) else { throw InventoryConflict("No active hold.") }
            ui.holds.removeAll { $0 == id }
            cycles[key]?.above = nil
            log("Automatic drying hold released")
        case .reviewed:
            guard let index = ui.history.firstIndex(where: { $0.id == e.id }) else { throw InventoryConflict("Entry unavailable.") }
            ui.history[index].review = false
            ui.revision += 1
        case .unload:
            guard let key = e.bay, let roll = ui.rolls[key], roll.id == e.id else { throw InventoryConflict("The roll changed.") }
            unload(key)
        case .load, .save, .replace:
            guard let key = e.bay, let tray = p.bays[key], let type = tray.type, let color = tray.color?.uppercased(),
                  tray.occupied == true, tray.remainPercent == nil, !type.isEmpty, !color.isEmpty,
                  e.material == type, e.color == color else { throw InventoryConflict("This bay is empty, changed or reports its own amount.") }
            let prior = ui.rolls[key]
            if e.action == .load {
                guard let i = ui.stored.firstIndex(where: { $0.id == e.id && $0.matches(tray) }) else {
                    throw InventoryConflict("Select a stored roll matching the bay’s material and color.")
                }
                let roll = ui.stored.remove(at: i)
                unload(key)
                ui.rolls[key] = roll
                log("Loaded \(roll.name)", roll:roll.id)
            } else {
                guard let capacity = e.capacity, (1...5000).contains(capacity), let grams = e.grams,
                      (0...Double(capacity)).contains(grams), let name = e.name?.trimmingCharacters(in:.whitespacesAndNewlines),
                      !name.isEmpty, name.count <= 50, e.id == prior?.id else {
                    throw InventoryConflict("Check the name, capacity and amount left.")
                }
                if e.action == .replace { unload(key) }
                let id = ui.rolls[key]?.id ?? UUID().uuidString
                ui.rolls[key] = .init(id:id, name:name, type:type, color:color, capacity:capacity, grams:grams)
                let before = prior.flatMap { $0.id == id ? $0.grams : nil } ?? 0
                log("\(name) · \(Int(grams.rounded())) g left", roll:id, delta:grams - before)
            }
            run?.uncertain.insert(key)
            try applyBalance(e,key:key,printer:p)
        }
    }
}

/// All changes in a transaction, including consumed run IDs, are replaced as
/// one file. Publish the new view or request heat only after the write succeeds.
public actor FilamentStore {
    struct Seed: Codable {
        var rolls: [String: Filament.Roll]
        var lastCounted: Int
        var threshold: Int
        var units: [Int]
    }
    struct Mirror: Encodable {
        var at: Int
        var rolls: [String: Filament.Roll]
        var autoDry: Bool
        var deduct: Bool
        var units: [Int]
        var holds: [Int]
        var trackingOwned: Bool
        var dryingOwned: Bool
        var threshold: Int
        var lastCounted: Int
    }
    private let file: URL
    private let bridge: URL
    private var book: FilamentBook
    private var dryingPolicy = Monitor.Revision()

    public struct Observation: Sendable {
        public let commands: [PrinterCommand]
        public let confirmed: [String]
        public let alert: PrinterEvent?
        fileprivate let at: Int
        fileprivate let policy: Monitor.Revision

        func permits(_ command: PrinterCommand) -> Bool {
            if case .startDrying = command { return policy.current() }
            return true
        }
    }
    private var lastMirror = 0
    private var sample: Int?
    private var latest: FilamentSource?
    private let standalone: Bool
    private let controls: Bool
    private let usage: Bool
    private var lastRequest: UsageRequest?
    private var owner: PrinterRecord?

    /// A retired worker or a different printer can have the same task, plate,
    /// mapping and start second. Bind the receipt to this runtime as well.
    func bind(to record: PrinterRecord) throws {
        if let request = book.local?.request {
            if let ticket = request.ticket, ticket.printer != record.id { throw Installation.Failure.identity }
            if request.ticket?.generation != record.generation {
                var updated = book
                updated.local?.request?.ticket = UsageTicket(printer: record.id, generation: record.generation)
                try commit(updated)
            }
        }
        owner = record
    }

    func collected(_ p: PrinterSnapshot) -> Bool {
        latest?.collected(p, at: Int(Date.now.timeIntervalSince1970)) == true
    }

    public init(directory: URL, standalone: Bool = false, controls: Bool = false, usage: Bool = false) throws {
        self.standalone = standalone
        self.controls = controls
        self.usage = usage
        file = directory.appendingPathComponent("filament.json")
        bridge = directory.appendingPathComponent("bridge")
        let decoder = JSONDecoder()
        if FileManager.default.fileExists(atPath:file.path) {
            book = try decoder.decode(FilamentBook.self, from: Data(contentsOf:file))
        } else {
            var first = FilamentBook()
            let path = directory.appendingPathComponent("filament-seed.json")
            if standalone {
                first.ui.deduct = false
            } else if FileManager.default.fileExists(atPath:path.path) {
                let seed = try decoder.decode(Seed.self, from: Data(contentsOf:path))
                first.ui.rolls = seed.rolls
                first.lastCounted = seed.lastCounted
                first.ui.threshold = seed.threshold
                first.ui.units = seed.units
                first.ui.autoDry = !seed.units.isEmpty
                first.ui.trackingOwned = true
                first.ui.dryingOwned = true
                first.now = Int(Date.now.timeIntervalSince1970)
                first.log("Imported manual balances from Home Assistant")
                try JSONEncoder().encode(first).write(to:file,options:.atomic)
            }
            book = first
        }
        if standalone {
            guard !FileManager.default.fileExists(atPath: bridge.appendingPathComponent("source.json").path) else {
                throw InventoryConflict("Use a separate volume for a standalone installation.")
            }
            // A worker should only see a request for a re-observed live print.
            try Data("null".utf8).write(to:directory.appendingPathComponent("request.json"), options:.atomic)
            book.ui.trackingOwned = true
            book.ui.dryingOwned = controls
            book.ui.trackingReady = false
            book.ui.dryingReady = false
            book.ui.sourceFresh = false
            if !controls {
                book.ui.autoDry = false
                book.ui.queuedProfile = nil
            }
            if !usage { book.ui.deduct = false }
        }
        // An outage is not a humidity observation.
        for key in Array(book.cycles.keys) { book.cycles[key]?.above = nil }
        if standalone {
            // An operator opt-out must survive a second restart before MQTT reconnects.
            try JSONEncoder().encode(book).write(to: file, options: .atomic)
        }
    }

    var supply: SupplyCheck? {
        guard let current = book.local, !current.finished, !current.changed,
              book.run?.uncertain.isEmpty == true else { return nil }
        return current.supply
    }

    public var view: Filament {
        var v = book.ui
        if let s = book.run?.split, book.local?.changed == false, book.local?.finished == false, v.deduct {
            v.replacement = .init(bay:s.bay,layer:s.layer,remaining:s.remaining,
                                  applied:s.replacement != nil && s.replacement == v.rolls[s.bay]?.id)
        }
        v.history = v.history.enumerated().compactMap { $0.offset < 40 || $0.element.review ? $0.element : nil }
        return v
    }

    private func commit(_ next: FilamentBook) throws {
        // A policy edit does not change the monitor's printer revision.
        // Revoke the old authority before writing so a concurrent send
        // cannot race a user who opted out, stopped, or changed a roll.
        if next.ui.autoDry != book.ui.autoDry || next.ui.threshold != book.ui.threshold
            || next.ui.units != book.ui.units || next.ui.holds != book.ui.holds
            || next.ui.rolls != book.ui.rolls || next.dryingApprovals != book.dryingApprovals {
            dryingPolicy.end()
            dryingPolicy = Monitor.Revision()
        }
        try JSONEncoder().encode(next).write(to:file,options:.atomic)
        book = next
    }

    func beginMaterial(_ change: MaterialChange, revision: Int? = nil, authorization: PrinterAuthorization = .init()) throws {
        try authorization.requireCurrent()
        if let revision, revision != book.ui.revision { throw InventoryConflict("Reopen the spool. Its details changed.") }
        let now = Int(Date.now.timeIntervalSince1970)
        guard (book.pendingMaterial?.expires ?? 0) < now else { throw InventoryConflict("Waiting for a previous printer update.") }
        var next = book
        next.pendingMaterial = .init(change:change, expires:now+25, rollID:book.ui.rolls[change.key]?.id)
        try commit(next)
    }

    func edit(_ e: Filament.Edit, _ p: PrinterSnapshot, authorization: PrinterAuthorization = .init()) throws {
        try authorization.requireCurrent()
        if book.pendingMaterial?.change.key == e.bay, e.bay != nil {
            throw InventoryConflict("Wait for the printer to confirm its new settings.")
        }
        var next = book
        next.now = Int(Date.now.timeIntervalSince1970)
        try next.edit(e,p)
        try commit(next)
    }

    func manualStop(_ id: Int, authorization: PrinterAuthorization = .init()) throws {
        try authorization.requireCurrent()
        var next = book
        next.now = Int(Date.now.timeIntervalSince1970)
        next.manualStop(id)
        try commit(next)
    }

    public func observe(_ p: PrinterSnapshot, at date: Date = .now, events: [PrinterEvent] = []) throws -> Observation {
        let now = Int(date.timeIntervalSince1970)
        var next = book
        let source: FilamentSource?
        if standalone {
            let dir = file.deletingLastPathComponent()
            let result = usage ? try? JSONDecoder().decode(UsageResult.self,from:Data(contentsOf:dir.appendingPathComponent("usage.json"))) : nil
            source = next.standalone(p,now:now,controls:controls,usage:usage,result:result,owner:owner)
            let query = next.local.flatMap { $0.changed || $0.finished ? nil : $0.request }
            if usage && query != lastRequest {
                try JSONEncoder().encode(query).write(to:dir.appendingPathComponent("request.json"),options:.atomic)
                lastRequest = query
            }
        } else {
            source = try? JSONDecoder().decode(FilamentSource.self, from: Data(contentsOf:bridge.appendingPathComponent("source.json")))
        }
        latest = source
        next.lastSample = sample
        let confirmed = p.ams.filter { $0.drying != nil && book.cycles[String($0.id)]?.pending != nil }.map(\.displayName)
        if standalone { next.observeReplacement(p,source:source,events:events) }
        let commands = next.observe(p,source,now)
        let alert = standalone ? next.checkSupply(p,source) : nil
        // Avoid a write on every poll solely for the clock.
        next.now = book.now
        next.lastSample = nil
        if next != book { try commit(next) }
        sample = now
        if !standalone, now - lastMirror >= 30, let source, source.isFresh(now) {
            let export = Mirror(at:now, rolls:book.ui.rolls, autoDry:book.ui.autoDry, deduct:book.ui.deduct,
                units:book.ui.units, holds:book.ui.holds, trackingOwned:book.ui.trackingOwned,
                dryingOwned:book.ui.dryingOwned, threshold:book.ui.threshold, lastCounted:book.lastCounted)
            if (try? JSONEncoder().encode(export).write(to:bridge.appendingPathComponent("mirror.json"), options:.atomic)) != nil {
                lastMirror = now
            }
        }
        return Observation(commands: commands, confirmed: confirmed, alert: alert, at: now, policy: dryingPolicy)
    }

    /// Treat an unknown publish outcome differently from the rest of a batch
    /// that never reached the connection. Only the former needs a hold.
    func dispatch(_ observed: Observation, monitor: Monitor,
                  send: @Sendable (PrinterCommand, @Sendable () -> Bool) async throws -> Void) async throws {
        for (offset, command) in observed.commands.enumerated() {
            let report = await monitor.report
            guard let current = report.printer, report.recent(at: .now, within: 12),
                  canStart(command, snapshot: current), observed.permits(command),
                  let lease = try? await monitor.checkVersion(report.version, reserve: false) else {
                try discardUnsent(command, from: observed)
                continue
            }
            do {
                try await send(command) { lease.current && observed.permits(command) }
            } catch is PrinterConnection.NotConnected {
                // A local refusal happened before MQTT publish.
                try discardUnsent(command, from: observed)
            } catch {
                for unsent in observed.commands.dropFirst(offset + 1) {
                    try discardUnsent(unsent, from: observed)
                }
                throw error
            }
        }
    }

    /// Only for a known pre-publish refusal. An uncertain MQTT outcome
    /// keeps the pending marker and the existing hold on timeout.
    func discardUnsent(_ command: PrinterCommand, from observation: Observation) throws {
        guard case let .startDrying(id, _, _, _) = command,
              observation.commands.contains(command),
              book.cycles[String(id)]?.pending == observation.at else { return }
        var next = book
        next.cycles[String(id)]?.pending = nil
        next.cycles[String(id)]?.above = nil
        next.ui.reasons[String(id)] = "Start skipped after a status change"
        try commit(next)
    }

    public func canStart(_ command: PrinterCommand, snapshot p: PrinterSnapshot) -> Bool {
        guard !standalone || controls else { return false }
        if case .setMaterial(let change) = command {
            guard let pending = book.pendingMaterial, pending.change == change,
                  pending.expires > Int(Date.now.timeIntervalSince1970),
                  book.ui.rolls[change.key]?.id == pending.rollID,
                  let run = book.settlements.last?.run, p.jobName == run.name,
                  p.gcodeState == .finish, change.refusal(p) == nil else { return false }
            return true
        }
        let observation = standalone ? latest : try? JSONDecoder().decode(FilamentSource.self, from: Data(contentsOf:bridge.appendingPathComponent("source.json")))
        if standalone && (!controls || !book.ui.dryingReady) { return false }
        guard case let .startDrying(id,t,h,_) = command, !p.blocksAutomaticDrying,
              let u = p.ams.first(where: { $0.id == id }),
              u.supportsDrying == true, u.drying == nil, let humidity = u.humidityPercent, humidity > book.ui.threshold,
              book.ui.dryingReady, book.ui.autoDry, book.ui.units.contains(id), !book.ui.holds.contains(id),
              book.cycles[String(id)]?.pending != nil,
              let source = observation,
              source.isFresh(Int(Date.now.timeIntervalSince1970)), source.dryingFree, let plan = source.plan(u) else { return false }
        if standalone {
            var check = source
            check.trays = book.approvedMaterials(p)
            guard let current = check.plan(u), current.temperature == t, current.hours == h else { return false }
        }
        return plan.temperature == t && plan.hours == h
    }
}

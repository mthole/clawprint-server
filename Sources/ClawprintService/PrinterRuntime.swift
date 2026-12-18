import BambuKit
import Foundation
import Hummingbird
import Logging

/// One installation, one HTTPS listener. The routing table is immutable for
/// the life of the process. Operator grants are looked up on every request.
public final class PrinterRegistry: Sendable {
    private let lease: WriterLease
    private let primary: PrinterRuntime
    private let additional: [PrinterRuntime]
    private let apiEnabled: Bool
    private let retention: [URL]

    public init(config: Config, environment: [String:String], logger: Logger) async throws {
        let paired = environment["CLAWPRINT_PAIRING"] == "1"
        let native = paired || environment["CLAWPRINT_NATIVE"] == "1"
        let root = config.dataDirectory
        lease = try WriterLease(root)
        let layout = native ? try Installation.open(config) : nil
        guard native || !FileManager.default.fileExists(atPath: root.appendingPathComponent("printers.json").path)
        else { throw Installation.Failure.identity }
        // The pre-migration copy and retired printers must age out stills
        // even when nobody opens a camera or another event never arrives.
        retention = ([root] + (layout?.manifest.printers.compactMap { record in
            guard let directory = layout?.directory(record.id),
                  (try? directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false else { return nil }
            return directory
        } ?? [])).map { $0.appendingPathComponent("snapshots", isDirectory: true) }
        let viewers = try Viewers(directory: root)
        let pairing = paired ? try Pairing(directory: root) : nil
        apiEnabled = paired || config.apiToken != nil
        let primaryRecord = layout.flatMap { plan in
            plan.manifest.printers.first { $0.id == plan.manifest.legacyPrinterID }
        }
        primary = try await PrinterRuntime(config: config, environment: environment,
            viewers: viewers, pairing: pairing, layout: layout, record: primaryRecord, logger: logger)
        var others: [PrinterRuntime] = []
        if let layout {
            for record in layout.manifest.printers where record.id != layout.manifest.legacyPrinterID && record.active {
                let runtime = try await PrinterRuntime(config: config, environment: environment,
                    viewers: viewers, pairing: pairing, layout: layout, record: record, logger: logger)
                others.append(runtime)
            }
        }
        additional = others
        logger.notice("Loaded \(others.count + (primary.enabled ? 1 : 0)) printer runtime(s).")
    }

    public func router() -> Router<BasicRequestContext>? {
        apiEnabled ? primary.api.router(companions: additional.map(\.api)) : nil
    }

    public func run() async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { [retention] in
                while !Task.isCancelled {
                    for directory in retention { Camera.prune(directory) }
                    try? await Task.sleep(for: .seconds(3600))
                }
            }
            for runtime in [primary] + additional where runtime.enabled {
                group.addTask { await runtime.run() }
            }
        }
    }

    /// The read-only volume check must never bootstrap an empty installation.
    public static func checkDirectories(root: URL) throws -> [URL] {
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent("printers.json").path) else {
            guard !FileManager.default.fileExists(atPath: root.appendingPathComponent("printers").path)
            else { throw Installation.Failure.invalid }
            return [root]
        }
        let catalog = try Installation.read(root)
        guard catalog.schema == 1, catalog.printers.contains(where: { $0.id == catalog.legacyPrinterID }) else {
            throw Installation.Failure.invalid
        }
        let layout = Installation(root: root, manifest: catalog)
        return try catalog.printers.filter(\.active).map { record in
            guard PrinterRecord.validID(record.id) else { throw Installation.Failure.invalid }
            let dir = layout.directory(record.id)
            try Installation.checkDirectory(record, dir)
            return dir
        }
    }
}

struct PrinterRuntime: Sendable {
    let api: HTTPAPI
    let connection: PrinterConnection
    let pushes: PushCoordinator?
    let cameraMode: CameraMode
    let logger: Logger
    let enabled: Bool

    init(config base: Config, environment: [String:String], viewers: Viewers, pairing: Pairing?,
         layout: Installation?, record: PrinterRecord?, logger: Logger) async throws {
        var config = base
        let root = base.dataDirectory
        let legacy = record?.id == layout?.manifest.legacyPrinterID
        let scope = record.map { PrinterScope(root: root, record: $0, legacy: legacy) }
        self.enabled = record?.active ?? true
        self.logger = logger
        var credentialOK = true
        if let layout, let record {
            config.dataDirectory = layout.directory(record.id)
            if !legacy {
                guard let host = record.host, let serial = record.serial else { throw Installation.Failure.invalid }
                config.printerHost = host
                config.printerSerial = serial
                config.apns = nil
                let secret = URL(fileURLWithPath: environment["PRINTER_ACCESS_CODE_FILE"] ?? "/printer/code")
                    .deletingLastPathComponent().appendingPathComponent(record.id + ".code")
                let code = (try? String(contentsOf: secret, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                credentialOK = (8...32).contains(code.utf8.count) && code.utf8.allSatisfy(PrinterManifest.alphanumeric)
                config.accessCode = code
                if !credentialOK { logger.warning("A printer needs its local access code. Its controls and camera are offline.") }
            }
        }
        let credentialAvailable = credentialOK
        let controls = enabled && environment["CLAWPRINT_CONTROLS"] == "1" && (legacy || record?.controls == true)
        let usage = enabled && environment["CLAWPRINT_USAGE"] == "1" && (legacy || record?.usage == true)
        let directory = config.dataDirectory
        let log = try EventLog(directory: directory)
        let monitor = Monitor()
        let filament = enabled ? try FilamentStore(directory: directory, standalone: layout != nil, controls: controls, usage: usage) : nil
        if let record { try await filament?.bind(to: record) }
        let store = try DeviceStore(directory: directory)
        let planner = await store.state.planner
        // v1 push registrations belong only to the original printer.
        let coordinator: PushCoordinator? = pairing == nil && legacy && enabled ? try config.apns.map {
            PushCoordinator(sender: try APNsClient(credentials: $0), store: store, planner: planner, logger: logger)
        } : nil
        self.pushes = coordinator
        let connection = PrinterConnection(config: config, monitor: monitor, logger: logger) {
            credentialAvailable && (scope?.active ?? true)
        }
        self.connection = connection
        let camera = enabled && credentialOK ? try config.go2rtc.map {
            try Camera(go2rtc: $0, stream: scope?.stream ?? "printer", dataDirectory: directory, monitor: monitor)
        } : nil
        cameraMode = CameraMode(setting: legacy ? environment["CLAWPRINT_CAMERA_MODE"] : record?.cameraMode)
        let relay: NotificationRelay? = pairing != nil && legacy && enabled && environment["CLAWPRINT_RELAY"] != "0"
            ? try NotificationRelay(directory: directory, installation: root) : nil
        var endpoint = HTTPAPI(apiToken: pairing == nil ? (base.apiToken ?? "") : "", monitor: monitor,
            store: store, camera: camera, eventLog: log, filament: filament,
            sendCommand: { command in try await connection.send(command) },
            onRegister: { device in await coordinator?.registered(device) })
        endpoint.guardedSend = { command, check in try await connection.send(command, authorized: check) }
        endpoint.scope = scope
        endpoint.viewers = viewers
        endpoint.webDirectory = URL(fileURLWithPath: environment["CLAWPRINT_WEB"] ?? "/app/web", isDirectory: true)
        endpoint.behindProxy = environment["CLAWPRINT_TLS"] == nil
        if legacy, let labels = environment["CLAWPRINT_AMS_LABELS"] {
            endpoint.unitNames = (try? JSONDecoder().decode([String:String].self, from: Data(labels.utf8))) ?? [:]
        }
        endpoint.pairing = pairing
        endpoint.relay = relay
        endpoint.pushesEnabled = coordinator != nil
        endpoint.name = String((record?.name ?? environment["PRINTER_NAME"] ?? "H2C").prefix(40))
        endpoint.commandsEnabled = controls && credentialOK
        endpoint.usageEnabled = usage
        self.api = endpoint
    }

    private var active: Bool { api.scope?.active ?? true }

    func run() async {
        guard let filament = api.filament, active else { return }
        let monitor = api.monitor, log = api.eventLog, camera = api.camera, relay = api.relay
        let controls = api.commandsEnabled
        await withTaskGroup(of: Void.self) { group in
        group.addTask { await connection.run() }
        if let camera, cameraMode != .onDemand {
            group.addTask {
                while !Task.isCancelled && active {
                    let ready = await monitor.ready
                    if ready,
                       await cameraMode.shouldWarm(printing: monitor.snapshot?.isPrinting == true,
                                                   reported: monitor.lastReportAt, now: Date()) {
                        await camera.keepVideoWarm()
                    }
                    try? await Task.sleep(for: .seconds(3))
                }
            }
        }
        if let relay { group.addTask { await relay.run() } }
        group.addTask {
            for await emitted in monitor.events {
                guard active else { break }
                let event = emitted.event
                logger.notice("event \(event.kind.rawValue)")
                do { try await log.append(event) } catch { logger.error("Could not append to printer history.") }
                // At most 6 s: the alert's extension fetches the still when the alert arrives.
                if event.wantsSnapshot, let camera {
                    do { try await camera.keepFrame(for: event.id) } catch { logger.warning("no frame for the alert: \(error)") }
                }
                guard active else { break }
                relay?.submit(.event(event, emitted.snapshot))
                await pushes?.handle(event, snapshot: emitted.snapshot)
            }
        }
        group.addTask {
            while !Task.isCancelled && active {
                if await monitor.ready, let p = await monitor.snapshot, let last = await monitor.lastReportAt, Date.now.timeIntervalSince(last) < 15 {
                    do {
                        let recent = (try? await log.recent()) ?? []
                        let changes = try await filament.observe(p,events:recent)
                        if let alert = changes.alert { await monitor.reportShortage(alert) }
                        for unit in changes.confirmed { relay?.submit(.drying); await pushes?.dryerConfirmed(unit) }
                        for command in changes.commands where controls {
                            let report = await monitor.report
                            guard let current = report.printer, report.recent(at: .now, within: 12),
                                  await filament.canStart(command, snapshot: current),
                                  let lease = try? await monitor.checkVersion(report.version, reserve: false) else { continue }
                            try await connection.send(command) { lease.current }
                        }
                    } catch { logger.error("Unable to persist filament state or request drying") }
                }
                try? await Task.sleep(for:.seconds(3))
            }
        }
        // Live Activity progress, checked every 10 s (the planner sends at most once a minute).
        group.addTask {
            while !Task.isCancelled && active {
                try? await Task.sleep(for: .seconds(10))
                // Only on fresh reports: refreshing a stale snapshot would hide an offline printer.
                if await monitor.ready, let s = await monitor.snapshot, let last = await monitor.lastReportAt, Date().timeIntervalSince(last) < 30 {
                    relay?.submit(.tick(s))
                    await pushes?.progress(s)
                } else {
                    relay?.submit(.tick(nil))
                }
            }
        }
        group.addTask {
            while !Task.isCancelled && active {
                try? await Task.sleep(for: .seconds(5))
                await monitor.tick(now: Date())
            }
        }
    }
    }
}

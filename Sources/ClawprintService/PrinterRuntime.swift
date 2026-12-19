import BambuKit
import Foundation
import Hummingbird
import Logging

import Synchronization

/// One HTTPS listener. Replace the route table atomically after setup. Existing
/// requests finish against their original runtimes and still recheck grants.
public final class PrinterRegistry: Sendable {
    private let lease: WriterLease
    private let primary: PrinterRuntime
    private let additional: Mutex<[PrinterRuntime]>
    private let initial: [PrinterRuntime]
    private let routes = Mutex<RouterResponder<BasicRequestContext>?>(nil)
    private let additions = AsyncStream<PrinterRuntime>.makeStream()
    private let apiEnabled: Bool
    private let retention: [URL]
    private let retired: [@Sendable () async -> Void]

    public init(config: Config, environment: [String:String], logger: Logger) async throws {
        let paired = environment["CLAWPRINT_PAIRING"] == "1"
        let native = paired || environment["CLAWPRINT_NATIVE"] == "1"
        let root = config.dataDirectory
        lease = try WriterLease(root)
        let layout = native ? try Installation.open(config) : nil
        let keys = URL(fileURLWithPath: environment["PRINTER_ACCESS_CODE_FILE"] ?? "/printer/code").deletingLastPathComponent()
        if let layout { try PrinterSetupService.recover(layout, keys: keys) }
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
        let sender = try paired ? nil : config.apns.map { try APNsClient(credentials: $0) }
        primary = try await PrinterRuntime(config: config, environment: environment,
            viewers: viewers, pairing: pairing, layout: layout, record: primaryRecord, logger: logger, sender: sender)
        var others: [PrinterRuntime] = []
        var closures = [@Sendable () async -> Void]()
        if let layout {
            let enrollment = primary.api.relay
            let phones = primary.api.store
            for record in layout.manifest.printers where !record.active {
                let legacy = record.id == layout.manifest.legacyPrinterID
                let directory = layout.directory(record.id)
                if record.removed && !legacy && !FileManager.default.fileExists(atPath: directory.path) { continue }
                try Installation.checkDirectory(record, directory)
                let scope = PrinterScope(root: root, record: record, legacy: legacy)
                if let enrollment, FileManager.default.fileExists(atPath: directory.appendingPathComponent("relay-state.json").path) {
                    let relay = legacy ? enrollment : try NotificationRelay(directory: directory, transport: HostedRelay(),
                        installation: root, binding: scope, enrollment: enrollment)
                    closures.append {
                        while !Task.isCancelled {
                            if await relay.retirePrinter() { return }
                            try? await Task.sleep(for: .seconds(60))
                        }
                    }
                }
                if let sender, FileManager.default.fileExists(atPath: directory.appendingPathComponent("state.json").path) {
                    let store = legacy ? phones : try DeviceStore(directory: directory)
                    closures.append {
                        while !Task.isCancelled {
                            if await store.retirePrinter(using: sender) { return }
                            try? await Task.sleep(for: .seconds(60))
                        }
                    }
                }
            }
            for record in layout.manifest.printers where record.id != layout.manifest.legacyPrinterID && record.active {
                let runtime = try await PrinterRuntime(config: config, environment: environment,
                    viewers: viewers, pairing: pairing, layout: layout, record: record, logger: logger,
                    enrollment: primary.api.relay, sender: sender, devices: primary.api.store)
                others.append(runtime)
            }
        }
        initial = others
        additional = Mutex(others)
        retired = closures
        if apiEnabled {
            let setup = layout == nil ? nil : PrinterSetupService(config: config,
                keys: keys,
                server: environment["CLAWPRINT_HOST"], paired: paired, probe: { machine in
                    try await PrinterConnection(config: machine, monitor: Monitor(), logger: logger).verifyPrinter()
                }, prepare: { [weak self] installation, record in
                    guard let self else { throw SetupFailure.changed }
                    let runtime = try await PrinterRuntime(config: config, environment: environment,
                        viewers: viewers, pairing: pairing, layout: installation, record: record, logger: logger,
                        enrollment: self.primary.api.relay, sender: sender, devices: self.primary.api.store)
                    return { [weak self] in self?.publish(runtime) }
                })
            self.management.withLock { $0 = setup }
            publish(nil)
        }
        logger.notice("Loaded \(others.count + (primary.enabled ? 1 : 0)) printer runtime(s).")
    }

    private let management = Mutex<PrinterSetupService?>(nil)

    private func publish(_ runtime: PrinterRuntime?) {
        let others = additional.withLock { all in
            if let runtime { all.append(runtime) }
            return all.map(\.api)
        }
        var api = primary.api
        api.setup = management.withLock { $0 }
        let next = api.router(companions: others).buildResponder()
        routes.withLock { $0 = next }
        if let runtime { additions.continuation.yield(runtime) }
    }

    public func responder() -> CallbackResponder<BasicRequestContext>? {
        guard apiEnabled else { return nil }
        return CallbackResponder { [self] request, context in
            guard let current = routes.withLock({ $0 }) else { return Response(status: .serviceUnavailable) }
            return try await current.respond(to: request, context: context)
        }
    }

    public func run() async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { [retention] in
                while !Task.isCancelled {
                    for directory in retention { Camera.prune(directory) }
                    try? await Task.sleep(for: .seconds(3600))
                }
            }
            for release in retired { group.addTask { await release() } }
            for runtime in [primary] + initial where runtime.enabled {
                group.addTask { await runtime.run() }
            }
            for await runtime in additions.stream {
                group.addTask { await runtime.run() }
                if let scope = runtime.api.scope {
                    let snapshots = scope.root.appendingPathComponent("printers/" + scope.id + "/snapshots")
                    group.addTask {
                        while !Task.isCancelled {
                            Camera.prune(snapshots)
                            try? await Task.sleep(for: .seconds(3600))
                        }
                    }
                }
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
         layout: Installation?, record: PrinterRecord?, logger: Logger,
         enrollment: NotificationRelay? = nil, sender: (any PushSender)? = nil, devices: DeviceStore? = nil) async throws {
        var config = base
        let root = base.dataDirectory
        let legacy = record?.id == layout?.manifest.legacyPrinterID
        let proxyKey = pairing == nil ? SetupAuthority.proxyKey(base.apiToken) : nil
        let scope = record.map { PrinterScope(root: root, record: $0, legacy: legacy, proxyOwner: proxyKey) }
        self.enabled = record?.active ?? true
        self.logger = logger
        var credentialOK = true
        if let layout, let record {
            config.dataDirectory = layout.directory(record.id)
            if !legacy {
                guard let host = record.host, let serial = record.serial else { throw Installation.Failure.invalid }
                config.printerHost = host
                config.printerSerial = serial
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
        // Keep registrations at the installation. Each coordinator owns exactly
        // one planner and an independent set of delivery channels.
        let direct: DirectAudience?
        if let scope, sender != nil, let token = base.apiToken {
            direct = DirectAudience(binding: scope, principal: .init(kind: "proxy", credential: token, canEdit: true),
                                    phones: devices ?? store, instance: viewers.instanceID,
                                    controls: controls && credentialOK)
        } else { direct = nil }
        let coordinator = (legacy || direct != nil) ? sender.map {
            PushCoordinator(sender: $0, store: store, planner: planner, logger: logger, direct: direct)
        } : nil
        self.pushes = coordinator
        let connection = PrinterConnection(config: config, monitor: monitor, logger: logger) {
            credentialAvailable && (scope?.active ?? true)
        }
        self.connection = connection
        let camera = enabled && credentialOK ? try config.go2rtc.map {
            try Camera(go2rtc: $0, stream: scope?.stream ?? "printer", dataDirectory: directory, monitor: monitor, printer: config)
        } : nil
        cameraMode = CameraMode(setting: legacy ? environment["CLAWPRINT_CAMERA_MODE"] : record?.cameraMode)
        let relay: NotificationRelay?
        if pairing != nil && environment["CLAWPRINT_RELAY"] != "0" {
            relay = try NotificationRelay(directory: directory, transport: HostedRelay(), installation: root,
                                          binding: legacy ? nil : scope, enrollment: enrollment)
        } else { relay = nil }
        var endpoint = HTTPAPI(apiToken: pairing == nil ? (base.apiToken ?? "") : "", monitor: monitor,
            store: store, camera: camera, eventLog: log, filament: filament,
            sendCommand: { command in try await connection.send(command) },
            onRegister: { device in await coordinator?.registered(device) })
        endpoint.guardedSend = { command, check in try await connection.send(command, authorized: check) }
        endpoint.scope = scope
        if let scope { endpoint.personality = PrinterPersonality(scope: scope) }
        endpoint.viewers = viewers
        endpoint.webDirectory = URL(fileURLWithPath: environment["CLAWPRINT_WEB"] ?? "/app/web", isDirectory: true)
        endpoint.behindProxy = environment["CLAWPRINT_TLS"] == nil
        if legacy, let labels = environment["CLAWPRINT_AMS_LABELS"] {
            endpoint.unitNames = (try? JSONDecoder().decode([String:String].self, from: Data(labels.utf8))) ?? [:]
        }
        endpoint.pairing = pairing
        endpoint.relay = relay
        endpoint.direct = direct
        endpoint.pushesEnabled = coordinator != nil
        endpoint.name = String((record?.name ?? environment["PRINTER_NAME"] ?? "Bambu Lab").prefix(40))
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
        if let pushes { group.addTask { await pushes.run() } }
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
                pushes?.submit(.event(event, emitted.snapshot))
            }
        }
        group.addTask {
            while !Task.isCancelled && active {
                if await monitor.ready, let p = await monitor.snapshot, let last = await monitor.lastReportAt, Date.now.timeIntervalSince(last) < 15 {
                    do {
                        let recent = (try? await log.recent()) ?? []
                        let changes = try await filament.observe(p,events:recent)
                        if let alert = changes.alert { await monitor.reportShortage(alert) }
                        for unit in changes.confirmed { relay?.submit(.drying); pushes?.submit(.drying(unit)) }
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
                    pushes?.submit(.tick(s))
                } else {
                    relay?.submit(.tick(nil))
                    pushes?.submit(.tick(nil))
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

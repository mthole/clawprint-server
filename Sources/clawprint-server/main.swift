import AsyncHTTPClient
import BambuKit
import ClawprintService
import Foundation
import Hummingbird
import Logging
import NIOSSL
import HummingbirdCore
import HummingbirdTLS

LoggingSystem.bootstrap { label in
    var handler = StreamLogHandler.standardOutput(label: label)
    handler.logLevel = ProcessInfo.processInfo.environment["LOG_LEVEL"].flatMap(Logger.Level.init(rawValue:)) ?? .info
    return handler
}
let logger = Logger(label: "clawprint")

// `clawprint-server replay <recording.jsonl>`: runs the event engine over a recording (lines of {"t": unix seconds, "msg": report}) and prints the events.
let arguments = CommandLine.arguments
// Verify an existing data volume without a network, printer code or push key.
// Only aggregate counts are reported. Mount the volume read-only.
if arguments.count == 2, arguments[1] == "check-data" {
    let path = ProcessInfo.processInfo.environment["CLAWPRINT_DATA"] ?? "/data"
    let dir = URL(fileURLWithPath: path, isDirectory: true)
    do {
        guard FileManager.default.fileExists(atPath: dir.appendingPathComponent("filament.json").path) else {
            print("No filament inventory in this volume")
            exit(2)
        }
        let inventory = try FilamentStore(directory: dir)
        let registry = try DeviceStore(directory: dir)
        let ui = await inventory.view
        let state = await registry.state
        print("Inventory readable. Rolls \(ui.rolls.count), stored \(ui.stored.count), units \(ui.units.count).")
        print("Auto-dry \(ui.autoDry), threshold \(ui.threshold)%, deductions \(ui.deduct).")
        print("Notification registry readable. Devices \(state.devices.count), channels \(state.channels.count).")
        exit(0)
    } catch {
        print("Cannot open this data version. Keep the current service running.")
        exit(1)
    }
}
// `clawprint-server apns-check`: one sandbox alert to a made-up token. "400 BadDeviceToken"
// means the key, JWT and HTTP/2 all work; nobody receives anything. Then a test channel.
if arguments.count == 2, arguments[1] == "apns-check" {
    guard let credentials = try Config.apnsFromEnvironment(ProcessInfo.processInfo.environment) else {
        print("APNS_KEY_FILE or APNS_KEY is not set"); exit(2)
    }
    let client = try APNsClient(credentials: credentials)
    let e = PrinterEvent(kind: .finished, at: Date(), jobName: "apns-check")
    do {
        try await client.send(Pushes.alert(for: e), toDevice: String(repeating: "0", count: 64), environment: .sandbox)
        print("sent (unexpected for a made-up token)")
    } catch {
        print(error)
    }
    // And a broadcast channel, made and deleted at once (needs Broadcast Capability.
    do {
        let id = try await client.createChannel(environment: .sandbox)
        try await client.deleteChannel(id, environment: .sandbox)
        print("broadcast channel: created and deleted")
    } catch {
        print("broadcast channel: \(error)")
    }
    exit(0)
}
if arguments.count > 1 {
    guard arguments.count == 3, arguments[1] == "replay" else {
        FileHandle.standardError.write(Data("usage: clawprint-server [replay <recording.jsonl> | check-data | apns-check]\n".utf8))
        exit(2)
    }
    let events = try await replay(URL(fileURLWithPath: arguments[2]))
    let time = Date.FormatStyle(date: .omitted, time: .standard)
    for e in events {
        print("\(e.at.formatted(time))  \(e.kind.rawValue)  \(e.body)")
    }
    print("\(events.count) events")
    exit(0)
}

let config: Config
do {
    config = try Config.fromEnvironment()
} catch {
    logger.critical("\(error)")
    exit(1)
}

let environment = ProcessInfo.processInfo.environment
let paired = environment["CLAWPRINT_PAIRING"] == "1"
let controls = environment["CLAWPRINT_CONTROLS"] == "1"
let tlsDirectory = environment["CLAWPRINT_TLS"]
let usage = environment["CLAWPRINT_USAGE"] == "1"
let log = try EventLog(directory: config.dataDirectory)
let monitor = Monitor()
let native = paired || environment["CLAWPRINT_NATIVE"] == "1"
let filament = try FilamentStore(directory: config.dataDirectory, standalone: native, controls: controls, usage: usage)
let store = try DeviceStore(directory: config.dataDirectory)
let savedPlanner = await store.state.planner
let pushes: PushCoordinator? = paired ? nil : try config.apns.map {
    PushCoordinator(sender: try APNsClient(credentials: $0), store: store, planner: savedPlanner, logger: logger)
}
if pushes == nil { logger.info("Local mode. Events are available in the app.") }
let connection = PrinterConnection(config: config, monitor: monitor, logger: logger)
let camera = try config.go2rtc.map { try Camera(go2rtc: $0, dataDirectory: config.dataDirectory) }
let viewers = try Viewers(directory: config.dataDirectory)
let registry = paired ? try Pairing(directory: config.dataDirectory) : nil
let relay: NotificationRelay? = paired && environment["CLAWPRINT_RELAY"] != "0"
    ? try NotificationRelay(directory: config.dataDirectory) : nil
let api = (paired ? "" : config.apiToken).map {
    var endpoint = HTTPAPI(apiToken: $0, monitor: monitor, store: store, camera: camera, eventLog: log, filament: filament,
            sendCommand: { command in try await connection.send(command) },
            onRegister: { device in await pushes?.registered(device) })
    endpoint.viewers = viewers
    endpoint.webDirectory = URL(fileURLWithPath: environment["CLAWPRINT_WEB"] ?? "/app/web", isDirectory: true)
    endpoint.behindProxy = tlsDirectory == nil
    if let labels = environment["CLAWPRINT_AMS_LABELS"] {
        endpoint.unitNames = (try? JSONDecoder().decode([String:String].self, from: Data(labels.utf8))) ?? [:]
    }
    endpoint.pairing = registry
    endpoint.relay = relay
    endpoint.pushesEnabled = pushes != nil && !paired
    endpoint.name = String((environment["PRINTER_NAME"] ?? "H2C").prefix(40))
    endpoint.commandsEnabled = controls
    endpoint.usageEnabled = usage
    return endpoint
}
if api == nil { logger.warning("no CLAWPRINT_API_TOKEN: the API is off") }

await withTaskGroup(of: Void.self) { group in
    group.addTask { await connection.run() }
    let cameraMode = CameraMode(setting: environment["CLAWPRINT_CAMERA_MODE"])
    if let camera, cameraMode != .onDemand {
        group.addTask {
            while !Task.isCancelled {
                if await cameraMode.shouldWarm(printing: monitor.snapshot?.isPrinting == true,
                                               reported: monitor.lastReportAt, now: Date()) {
                    await camera.keepVideoWarm()
                }
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }
    if let relay { group.addTask { await relay.run() } }
    if let api {
        group.addTask {

            // Hummingbird handles SIGTERM. When the API stops, for that or a failure, the whole
            // service stops: Docker restarts it rather than leaving it running without an API.
            do {
                let builder: HTTPServerBuilder
                if let dir = tlsDirectory {
                    let certs = try NIOSSLCertificate.fromPEMFile(dir + "/server.pem")
                    let key = try NIOSSLPrivateKey(file: dir + "/server.key", format: .pem)
                    var tls = TLSConfiguration.makeServerConfiguration(certificateChain: certs.map { .certificate($0) }, privateKey: .privateKey(key))
                    tls.minimumTLSVersion = .tlsv12
                    builder = try .tls(tlsConfiguration: tls)
                } else {
                    guard environment["CLAWPRINT_PROXY"] == "1" else {
                        logger.critical("Configure TLS or an explicit local HTTPS proxy."); exit(2)
                    }
                    builder = .http1()
                }
                let app = Application(responder: api.router().buildResponder(), server: builder,
                    configuration: .init(address: .hostname("0.0.0.0", port: config.port)), logger: logger)
                try await app.runService()
                logger.notice("API stopped; exiting")
                exit(0)
            } catch {
                logger.critical("API stopped: \(error)")
                exit(1)
            }
        }
    }
    group.addTask {
        for await emitted in monitor.events {
            let event = emitted.event
            logger.notice("event \(event.kind.rawValue)")
            do { try await log.append(event) } catch { logger.error("couldn't log event: \(error)") }
            // At most 6 s: the alert's extension fetches the still when the alert arrives.
            if event.wantsSnapshot, let camera {
                do { try await camera.keepFrame(for: event.id) } catch { logger.warning("no frame for the alert: \(error)") }
            }
            relay?.submit(.event(event, emitted.snapshot))
            await pushes?.handle(event, snapshot: emitted.snapshot)
        }
    }
    group.addTask {
        while !Task.isCancelled {
            if let p = await monitor.snapshot, let last = await monitor.lastReportAt, Date.now.timeIntervalSince(last) < 15 {
                do {
                    let recent = (try? await log.recent()) ?? []
                    let changes = try await filament.observe(p,events:recent)
                    if let alert = changes.alert { await monitor.reportShortage(alert) }
                    for unit in changes.confirmed { relay?.submit(.drying); await pushes?.dryerConfirmed(unit) }
                    for command in changes.commands where controls {
                        guard let current = await monitor.snapshot, let stamp = await monitor.lastReportAt,
                              Date.now.timeIntervalSince(stamp) < 15,
                              await filament.canStart(command, snapshot:current) else { continue }
                        try await connection.send(command)
                    }
                } catch { logger.error("Unable to persist filament state or request drying") }
            }
            try? await Task.sleep(for:.seconds(3))
        }
    }
    // Live Activity progress, checked every 10 s (the planner sends at most once a minute).
    group.addTask {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(10))
            // Only on fresh reports: refreshing a stale snapshot would hide an offline printer.
            if let s = await monitor.snapshot, let last = await monitor.lastReportAt, Date().timeIntervalSince(last) < 30 {
                relay?.submit(.tick(s))
                await pushes?.progress(s)
            } else {
                relay?.submit(.tick(nil))
            }
        }
    }
    group.addTask {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(5))
            await monitor.tick(now: Date())
        }
    }
}

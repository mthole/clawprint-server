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
        for dir in try PrinterRegistry.checkDirectories(root: dir) {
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
        }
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
let tlsDirectory = environment["CLAWPRINT_TLS"]
let registry: PrinterRegistry
do {
    registry = try await PrinterRegistry(config: config, environment: environment, logger: logger)
} catch {
    logger.critical("Cannot open the printer registry. Check the original serial, data, access rights and exclusive writer.")
    exit(1)
}
await withTaskGroup(of: Void.self) { group in
    group.addTask { await registry.run() }
    if let router = registry.router() {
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
                let app = Application(responder: router.buildResponder(), server: builder,
                    configuration: .init(address: .hostname("0.0.0.0", port: config.port)), logger: logger)
                try await app.runService()
                logger.notice("API stopped; exiting")
                exit(0)
            } catch {
                logger.critical("API stopped: \(error)")
                exit(1)
            }
        }
    } else { logger.warning("No API token. The API is off.") }
}

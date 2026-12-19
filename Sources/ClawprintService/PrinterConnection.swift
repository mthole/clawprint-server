import BambuKit
import Foundation
import Logging
import MQTTNIO
import NIOCore
import NIOPosix
import NIOSSL

/// Keeps one MQTT connection to the printer for as long as `run()` runs: subscribes to its
/// reports, asks for a whole report on connect and every `pushAllEvery`, and reconnects with
/// backoff (1 s doubling to a minute) when the connection drops.
///
/// The printer's certificate is self-signed by Bambu, so it isn't checked; deploy only on
/// a trusted printer network.
public actor PrinterConnection {
    private let config: Config
    private let monitor: Monitor
    private let logger: Logger
    private var client: MQTTClient?
    private var sequence = 0
    private var validated = false
    private let current: @Sendable () -> Bool

    public init(config: Config, monitor: Monitor, logger: Logger, current: @escaping @Sendable () -> Bool = { true }) {
        self.current = current
        self.config = config
        self.monitor = monitor
        self.logger = logger
    }

    var requestTopic: String { "device/\(config.printerSerial)/request" }
    var reportTopic: String { "device/\(config.printerSerial)/report" }

    public func run() async {
        await monitor.disconnected()
        var backoff: Double = 1
        while !Task.isCancelled && current() {
            let started = ContinuousClock.now
            do {
                try await session()
            } catch is CancellationError {
                break
            } catch {
                logger.warning("Printer disconnected. Check LAN access, IP and code if this persists.")
            }
            await monitor.disconnected()
            // A connection that lasted a while resets the backoff.
            if ContinuousClock.now - started > .seconds(60) { backoff = 1 }
            try? await Task.sleep(for: .seconds(backoff))
            backoff = min(backoff * 2, 60)
        }
    }

    /// Sends a command to the printer. Throws if not connected or the command is invalid.
    public func send(_ command: PrinterCommand, authorized: @Sendable () -> Bool = { true }) async throws {
        if case .pushAll = command {} else { guard validated else { throw NotConnected() } }
        guard let client, client.isActive() else { throw NotConnected() }
        sequence += 1
        let payload = try command.payload(sequenceID: String(sequence))
        let data = try JSONEncoder().encode(payload)
        // No actor hop between the final grant/command check and MQTT.
        guard current(), authorized() else { throw NotConnected() }
        try await client.publish(to: requestTopic, payload: ByteBuffer(bytes: data), qos: .atMostOnce)
    }

    public struct NotConnected: Error {}
    struct ConnectionClosed: Error {}
    struct SubscriptionRefused: Error {}
    struct PrinterSilent: Error {}
    struct WrongPrinter: Error {}

    /// A broker can deliver unrelated messages. Require the configured serial's
    /// exact topic. Reject a conflicting identity before merging ANY fields.
    static func accepts(topic: String, payload: Data, serial: String) -> Bool {
        guard topic == "device/\(serial)/report" else { return false }
        guard let json = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else { return false }
        for section in [json, json["print"] as? [String: Any] ?? [:]] {
            for field in ["sn", "printer_serial"] {
                if let given = section[field] as? String, !given.isEmpty, given.uppercased() != serial.uppercased() {
                    return false
                }
            }
        }
        return true
    }

    private func process(topic: String, payload: Data, client: MQTTClient) async throws {
        guard current(), self.client === client,
              Self.accepts(topic: topic, payload: payload, serial: config.printerSerial) else {
            validated = false
            monitor.videoSession.disconnect()
            throw WrongPrinter()
        }
        await monitor.receive(payload, at: Date())
        if await monitor.ready, self.client === client { validated = true }
    }

    /// The publish listener isn't Sendable; it is only ever iterated by one task.
    private struct ListenerBox: @unchecked Sendable { let listener: MQTTPublishListener }

    /// A single authenticated report before enrollment. This connection has
    /// no event consumers, persistence, retries, camera or command interface.
    func verifyPrinter() async throws {
        try await session(probe: true)
    }

    private func session(probe: Bool = false) async throws {
        var tls = TLSConfiguration.makeClientConfiguration()
        tls.certificateVerification = .none
        let client = MQTTClient(
            host: config.printerHost,
            port: 8883,
            identifier: "clawprint-\(UUID().uuidString.prefix(8))",
            eventLoopGroupProvider: .shared(MultiThreadedEventLoopGroup.singleton),
            logger: logger,
            configuration: .init(
                keepAliveInterval: .seconds(30),
                connectTimeout: .seconds(probe ? 5 : 10),
                // Without this, a broker that never answers CONNECT or SUBSCRIBE hangs forever.
                timeout: .seconds(probe ? 6 : 15),
                userName: "bblp",
                password: config.accessCode,
                useSSL: true,
                tlsConfiguration: .niossl(tls),
                // NIO won't send an IP address as the TLS server name; the printer's
                // certificate is issued to its serial anyway.
                sniServerName: config.printerSerial
            )
        )
        defer {
            validated = false
            monitor.videoSession.disconnect()
            self.client = nil
            try? client.syncShutdownGracefully()
        }
        let box = ListenerBox(listener: client.createPublishListener())
        try await client.connect(cleanSession: true)
        self.client = client
        await monitor.disconnected()
        let suback = try await client.subscribe(to: [MQTTSubscribeInfo(topicFilter: reportTopic, qos: .atMostOnce)])
        guard suback.returnCodes.allSatisfy({ $0 != .failure }) else { throw SubscriptionRefused() }
        logger.info("Connected to the printer.")
        try await send(.pushAll)

        let monitor = self.monitor, every = config.pushAllEvery, logger = self.logger
        let connectedAt = Date()
        // Either task ending (connection closed, a send failing, the printer gone quiet) ends
        // the session; run() then reconnects.
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                var reported = false
                for await result in box.listener {
                    let message = try result.get()
                    try await self.process(topic: message.topicName, payload: Data(message.payload.readableBytesView), client: client)
                    if probe, await monitor.ready { return }
                    if !reported, let s = await monitor.snapshot {
                        reported = true
                        let layer = s.layer.map { l in "layer \(l)/\(s.totalLayers ?? 0)" } ?? "no layer"
                        logger.info("printer is \(s.gcodeState), \(layer)")
                    }
                }
                throw ConnectionClosed()
            }
            group.addTask { [weak self] in
                // Ask for a whole report every `every`, and sooner when reports stop; if a
                // minute and a half passes with none, the connection is open but dead.
                if probe {
                    try await Task.sleep(for: .seconds(14))
                    throw PrinterSilent()
                }
                var lastPushAll = Date()
                while true {
                    try await Task.sleep(for: .seconds(10))
                    let now = Date()
                    let last = max(await monitor.lastReportAt ?? connectedAt, connectedAt)
                    let quiet = now.timeIntervalSince(last)
                    if quiet > 90 { throw PrinterSilent() }
                    if quiet > 30 || now.timeIntervalSince(lastPushAll) >= Double(every.components.seconds) {
                        try await self?.send(.pushAll)
                        lastPushAll = now
                    }
                }
            }
            try await group.next()
            group.cancelAll()
        }
    }
}

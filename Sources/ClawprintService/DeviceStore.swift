import BambuKit
import Foundation

/// A phone that wants pushes. Registered by the app (`POST /v1/devices`).
public struct Device: Codable, Sendable, Equatable {
    /// The APNs device token (hex), also the device's id here.
    public var token: String
    public var environment: APNsEnvironment
    public var name: String?
    /// For starting the Live Activity by push.
    public var pushToStartToken: String?
    /// The running activity's own token: used only while there is no broadcast channel.
    public var activityToken: String?
    public var registeredAt: Date
    var alertOptions: AlertOptions?

    public init(token: String, environment: APNsEnvironment, name: String? = nil, pushToStartToken: String? = nil,
                activityToken: String? = nil, registeredAt: Date = Date()) {
        self.token = token
        self.environment = environment
        self.name = name
        self.pushToStartToken = pushToStartToken
        self.activityToken = activityToken
        self.registeredAt = registeredAt
    }
}

/// The service's small amount of lasting state, in one JSON file (`state.json`) written
/// atomically. One user, a phone or two: a database would be ceremony.
public actor DeviceStore {
    public struct State: Codable, Sendable {
        public var devices: [Device] = []
        /// Live Activity broadcast channel per APNs environment.
        public var channels: [APNsEnvironment: String] = [:]
        public var planner = ActivityPlanner()
        // Older state files already contain the channel for the active print.
        var changingChannels: Bool?

        func channel(for printer: PrinterSnapshot, environment: APNsEnvironment) -> String? {
            guard changingChannels != true, printer.isPrinting, let active = planner.active else { return nil }
            if let current = printer.taskID, let expected = planner.activeTaskID {
                guard current == expected else { return nil }
            } else {
                guard active.jobName == printer.jobName else { return nil }
            }
            return channels[environment]
        }
    }

    private let url: URL
    public private(set) var state: State

    public init(directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        url = directory.appendingPathComponent("state.json")
        // Only a missing file means a fresh start; an unreadable one stops the service rather
        // than being overwritten with an empty state.
        if FileManager.default.fileExists(atPath: url.path) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            state = try decoder.decode(State.self, from: Data(contentsOf: url))
        } else {
            state = State()
        }
    }

    public var devices: [Device] { state.devices }

    /// Adds or updates a device. Fields left nil keep what was stored.
    public func register(_ device: Device) throws {
        if let i = state.devices.firstIndex(where: { $0.token == device.token }) {
            var d = state.devices[i]
            d.environment = device.environment
            d.name = device.name ?? d.name
            d.pushToStartToken = device.pushToStartToken ?? d.pushToStartToken
            d.activityToken = device.activityToken ?? d.activityToken
            state.devices[i] = d
        } else {
            state.devices.append(device)
        }
        try save()
    }

    /// Direct APNs installations use the phone's already-registered identifier.
    /// Registration refreshes keep these choices. A read never enrolls a device.
    func notificationOptions(for token: String, updating options: AlertOptions?) throws -> AlertOptions? {
        guard let i = state.devices.firstIndex(where: { $0.token == token }) else { return nil }
        let previous = state.devices[i].alertOptions
        guard let options else { return previous ?? AlertOptions() }
        state.devices[i].alertOptions = options
        do { try save() } catch {
            state.devices[i].alertOptions = previous
            throw error
        }
        return options
    }

    public func remove(token: String) throws {
        state.devices.removeAll { $0.token == token }
        try save()
    }

    /// Forget a dead push-to-start or activity token (not the device).
    public func dropToken(_ token: String) throws {
        for i in state.devices.indices {
            if state.devices[i].pushToStartToken == token { state.devices[i].pushToStartToken = nil }
            if state.devices[i].activityToken == token { state.devices[i].activityToken = nil }
        }
        try save()
    }

    public func clearActivityTokens() throws {
        for i in state.devices.indices { state.devices[i].activityToken = nil }
        try save()
    }

    public func setChannel(_ id: String?, for environment: APNsEnvironment) throws {
        state.channels[environment] = id
        try save()
    }

    func channelsReady(_ channels: [APNsEnvironment: String]) throws {
        state.channels = channels
        state.changingChannels = nil
        try save()
    }

    public func setPlanner(_ planner: ActivityPlanner, starting: Bool = false) throws {
        if starting { state.changingChannels = true }
        state.planner = planner
        try save()
    }

    private func save() throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(state).write(to: url, options: .atomic)
    }
}

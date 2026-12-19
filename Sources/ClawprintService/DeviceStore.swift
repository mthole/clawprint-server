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
        // Legacy files omit these fields.
        var channelStarts: [APNsEnvironment: Date]?
        var lastActivityPush: Date?
        var channelEnds: [ChannelEnd]?
        // Older state files already contain the channel for the active print.
        var changingChannels: Bool?

        func channel(for printer: PrinterSnapshot, environment: APNsEnvironment) -> String? {
            guard changingChannels != true, printer.isPrinting,
                  printer.taskID != nil || printer.jobName != nil, planner.matchesRun(printer) else { return nil }
            return channels[environment]
        }
    }

    /// Queue the exact end before sending it. A staged replacement also gets a
    /// provisional dismissal in case the process dies while APNs is accepting it.
    struct ChannelEnd: Codable, Sendable {
        let environment: APNsEnvironment
        var id: String
        let timestamp: Date
        let dismissAt: Date
        var content: PrintActivityAttributes.ContentState?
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
        state.channelStarts?[environment] = nil
        try save()
    }

    /// The service died during an initial start. No channel was advertised yet.
    /// Never use this partially replaced set for either progress or a final result.
    func isolateInterruptedStart(at now: Date) throws {
        guard state.changingChannels == true else { return }
        let previous = state
        var ends = state.channelEnds ?? []
        for (env, id) in state.channels {
            guard !ends.contains(where: { $0.environment == env && $0.id == id }) else { continue }
            ends.append(ChannelEnd(environment: env, id: id, timestamp: now - 3600, dismissAt: now, content: nil))
        }
        state.channelEnds = ends
        state.channels = [:]
        state.channelStarts = [:]
        for i in state.devices.indices { state.devices[i].activityToken = nil }
        do { try save() } catch { state = previous; throw error }
    }

    func channelsReady(_ channels: [APNsEnvironment: String], at now: Date = .now) throws {
        state.channels = channels
        state.channelStarts = channels.mapValues { _ in now }
        state.changingChannels = nil
        try save()
    }

    /// A pre-upgrade channel has no creation date. Start a conservative clock
    /// once, without changing the channel the phones already know.
    func dateExistingChannels(at now: Date) throws {
        var starts = state.channelStarts ?? [:]
        for env in state.channels.keys where starts[env] == nil { starts[env] = now }
        state.channelStarts = starts
        try save()
    }

    func stageReplacement(_ id: String, for environment: APNsEnvironment,
                          at now: Date, content: PrintActivityAttributes.ContentState) throws {
        let previous = state
        let timestamp = max(now, state.lastActivityPush ?? now) + 1
        let cleanup = ChannelEnd(environment: environment, id: id, timestamp: timestamp,
                                 dismissAt: now - 1, content: content)
        state.channelEnds = (state.channelEnds ?? []) + [cleanup]
        do { try save() } catch { state = previous; throw error }
    }

    /// Swap both the advertised channel and which card must be dismissed in one write.
    func replaceChannel(_ old: String, with new: String, for environment: APNsEnvironment,
                        at now: Date) throws -> Bool {
        guard state.changingChannels != true, state.planner.active != nil,
              state.channels[environment] == old, old != new,
              let index = state.channelEnds?.firstIndex(where: {
                  $0.environment == environment && $0.id == new
              }) else { return false }
        let previous = state
        state.channelEnds?[index].id = old
        state.channels[environment] = new
        state.channelStarts?[environment] = now
        state.lastActivityPush = max(now, state.lastActivityPush ?? now)
        do { try save() } catch { state = previous; throw error }
        return true
    }

    func resolve(_ entry: ChannelEnd, removeFromQueue: Bool) throws {
        guard let index = state.channelEnds?.firstIndex(where: {
            $0.id == entry.id && $0.environment == entry.environment
        }) else { return }
        if removeFromQueue { state.channelEnds?.remove(at: index) }
        else { state.channelEnds?[index].content = nil }
        try save()
    }

    /// APNs orders activity events by whole Unix seconds, including when a terminal
    /// report arrives during a start. Save the end together with the ended planner.
    @discardableResult
    public func setPlanner(_ planner: ActivityPlanner, starting: Bool = false,
                           sendingAt now: Date? = nil) throws -> Date? {
        let previous = state
        if starting { state.changingChannels = true }
        else if planner.active == nil { state.changingChannels = nil }
        state.planner = planner
        if let now {
            let last = previous.lastActivityPush ?? previous.planner.lastProgressAt ?? .distantPast
            let stamp = max(now, last + 1)
            state.lastActivityPush = stamp
            if planner.active == nil, let end = planner.lastEnd {
                var pending = state.channelEnds ?? []
                for (env, id) in state.channels {
                    pending.append(ChannelEnd(environment: env, id: id, timestamp: stamp,
                                              dismissAt: end.dismissAt, content: end.content))
                }
                state.channelEnds = pending
            }
        }
        do { try save() } catch { state = previous; throw error }
        return state.lastActivityPush
    }

    private func save() throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(state).write(to: url, options: .atomic)
    }
}

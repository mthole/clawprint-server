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
    var printers: [String: DirectFollow]?
    // New direct clients prove a stable, installation-local identity independently of APNs.
    var registration: String?
    var sequence: UInt64?

    func listening(to key: String) -> Device? {
        guard printers?[key]?.enabled ?? (key == "original") else { return nil }
        var selected = self
        selected.alertOptions = printers?[key]?.options ?? alertOptions
        // Per-activity tokens sent by old phones can only belong to the original.
        if key != "original" { selected.activityToken = nil }
        return selected
    }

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
    struct Retiring: Codable, Sendable {
        var channel: String
        var environment: APNsEnvironment
        var last: PrintActivityAttributes.ContentState?
        var activityToken: String?
        var dismissAt: Date?
        var timestamp: Date?
    }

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
        var listeners: [String: DirectListener]?
        var detached: [String: DirectPreferences]?
        var previousContent: PrintActivityAttributes.ContentState?
        var retiring: [String: Retiring]?
        // A phone may resend the old activity token during a push-to-start token rotation.
        // Keep only short-lived digests after APNs accepts an end.
        var closedTokens: [String: Date]?

        func channel(for printer: PrinterSnapshot, environment: APNsEnvironment) -> String? {
            guard changingChannels != true, printer.isPrinting,
                  printer.taskID != nil || printer.jobName != nil, planner.matchesRun(printer) else { return nil }
            return channels[environment]
        }
    }

    private var draining = false
    private var retryAt: [String: Date] = [:]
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

    public func register(_ device: Device) throws {
        try register(device, claim: nil)
    }

    /// A token can rotate before or after APNs rejects the old token. Rebind a
    /// *single* registration atomically and keep consent in either ordering.
    func register(_ device: Device, claim: DirectClaim?) throws {
        let byToken = state.devices.first { $0.token == device.token }
        let byClaim = claim.flatMap { c in state.devices.first { $0.registration == c.key } }
        let pending = claim.flatMap { state.detached?[$0.key] }
        if let claim {
            guard claim.valid, pending?.revoked != true,
                  claim.sequence > (byClaim?.sequence ?? pending?.sequence ?? 0),
                  byToken?.registration == nil || byToken?.registration == claim.key,
                  byClaim == nil || byToken == nil || byClaim == byToken else { throw RelayFailure.refused }
        }
        let old = byClaim ?? byToken
        var next = device
        if let token = next.activityToken, closed(token) { next.activityToken = nil }
        if old?.token == device.token && old?.environment == device.environment {
            next.pushToStartToken = device.pushToStartToken ?? old?.pushToStartToken
            if next.activityToken == nil, let active = old?.activityToken, !closed(active) {
                next.activityToken = active
            }
        }
        next.name = device.name ?? old?.name
        next.alertOptions = old?.alertOptions ?? pending?.alertOptions
        next.printers = old?.printers ?? pending?.printers
        next.registration = claim?.key ?? old?.registration
        next.sequence = claim?.sequence ?? old?.sequence
        let before = state
        if let old, let index = state.devices.firstIndex(where: { $0.token == old.token }) {
            state.devices[index] = next
        } else {
            state.devices.append(next)
        }
        if let claim { state.detached?[claim.key] = nil }
        do { try save() } catch { state = before; throw error }
    }

    /// A permanent sign-out also blocks delayed POSTs, including a request that
    /// timed out on the phone before Apple issued a replacement token.
    func unregister(_ claim: DirectClaim, token: String) throws {
        guard claim.valid else { throw RelayFailure.refused }
        let before = state
        state.devices.removeAll { $0.registration == claim.key || ($0.registration == nil && $0.token == token) }
        if state.detached == nil { state.detached = [:] }
        state.detached?[claim.key] = DirectPreferences(sequence: claim.sequence, revoked: true)
        do { try save() } catch { state = before; throw error }
    }

    /// A rejected APNs token is not a request to re-enable the default printer.
    func expire(token: String) throws {
        guard let old = state.devices.first(where: { $0.token == token }) else { return }
        let before = state
        if let key = old.registration, let sequence = old.sequence {
            if state.detached == nil { state.detached = [:] }
            state.detached?[key] = DirectPreferences(sequence: sequence, revoked: false,
                                                     alertOptions: old.alertOptions, printers: old.printers)
        }
        state.devices.removeAll { $0.token == token }
        do { try save() } catch { state = before; throw error }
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

    func printerPreference(_ input: PrinterNotificationRequest, for printer: String) throws -> PrinterNotificationState {
        guard let token = input.deviceToken, let i = state.devices.firstIndex(where: { $0.token == token })
        else { throw RelayFailure.disabled }
        let old = state.devices[i]
        let scope = input.scope
        var choice = old.printers?[scope] ?? DirectFollow(printer: printer, enabled: scope == "original")
        guard choice.printer == printer else { throw RelayFailure.disabled }
        if input.enabled != nil || input.inherit == true || input.options != nil {
            if let enabled = input.enabled {
                if enabled != choice.enabled { choice.id = UUID() }
                choice.enabled = enabled
            } else {
                guard choice.enabled else { throw RelayFailure.disabled }
                choice.options = input.inherit == true ? nil : input.options
            }
            var all = (old.printers ?? [:]).filter { $0.value.printer != printer }
            all[scope] = choice
            state.devices[i].printers = all
            do { try save() } catch { state.devices[i] = old; throw error }
        }
        return .init(scope: scope, registered: true, enabled: choice.enabled, inherited: choice.options == nil,
                     options: choice.options ?? old.alertOptions ?? AlertOptions())
    }

    func listeners(_ value: [String: DirectListener], retiring: [DirectListener], starting: Bool) throws {
        let previous = state
        // A replacement is provisional until its start is accepted. Commit the
        // listener and change the pending dismissal to the old card in one write.
        for (key, entry) in value {
            guard let index = state.channelEnds?.firstIndex(where: {
                $0.environment == entry.environment && $0.id == entry.channel
            }) else { continue }
            if let old = state.listeners?[key], old.consent == entry.consent, old.scope == entry.scope, old.environment == entry.environment, !starting {
                state.channelEnds?[index].id = old.channel
            } else {
                state.channelEnds?.remove(at: index)
            }
            state.lastActivityPush = max(state.lastActivityPush ?? .distantPast, entry.started)
        }
        for entry in retiring { queue(entry, ending: nil) }
        state.listeners = value
        if starting { state.changingChannels = nil; state.previousContent = nil }
        do { try save() } catch { state = previous; throw error }
    }

    public func remove(token: String) throws {
        let before = state
        if let old = state.devices.first(where: { $0.token == token }), let key = old.registration {
            if state.detached == nil { state.detached = [:] }
            state.detached?[key] = DirectPreferences(sequence: old.sequence ?? 0, revoked: true)
        }
        state.devices.removeAll { $0.token == token }
        do { try save() } catch { state = before; throw error }
    }

    /// Forget a dead push-to-start or activity token (not the device).
    public func dropToken(_ token: String) throws {
        for i in state.devices.indices {
            if state.devices[i].pushToStartToken == token { state.devices[i].pushToStartToken = nil }
            if state.devices[i].activityToken == token { state.devices[i].activityToken = nil }
        }
        try save()
    }

    private func tokenKey(_ token: String) -> String { "fallback/" + Pairing.digest(token) }

    private func closed(_ token: String) -> Bool {
        let id = tokenKey(token)
        return state.retiring?[id] != nil || (state.closedTokens?[id] ?? .distantPast) > Date.now
    }

    private func rememberClosed(_ token: String) {
        if state.closedTokens == nil { state.closedTokens = [:] }
        state.closedTokens?[tokenKey(token)] = Date.now.addingTimeInterval(24 * 60 * 60)
    }

    private func forgetActivityTokens() {
        for i in state.devices.indices {
            if let token = state.devices[i].activityToken { rememberClosed(token) }
            state.devices[i].activityToken = nil
        }
    }

    private func queue(_ item: Retiring) {
        let id = item.activityToken.map(tokenKey) ?? (item.environment.rawValue + "/" + item.channel)
        if state.retiring == nil { state.retiring = [:] }
        if state.retiring?[id] == nil {
            var pending = item
            pending.timestamp = item.timestamp ?? state.lastActivityPush
            state.retiring?[id] = pending
        }
    }

    private func queue(_ listener: DirectListener, ending: ActivityPlanner.Ended?) {
        queue(.init(channel: listener.channel, environment: listener.environment,
                    last: ending?.content ?? listener.last, dismissAt: ending?.dismissAt))
    }

    /// Persist a late end against this particular activity, even if another job starts before retry.
    func queueLateEnd(_ device: Device, ending: ActivityPlanner.Ended) throws {
        guard state.changingChannels != true, state.planner.active == nil, state.planner.lastEnd == ending,
              let token = device.activityToken, state.channels[device.environment] == nil,
              let i = state.devices.firstIndex(where: {
                  $0.token == device.token && $0.environment == device.environment && $0.activityToken == token
              }) else { return }
        let previous = state
        queue(.init(channel: "", environment: device.environment, last: ending.content,
                    activityToken: token, dismissAt: ending.dismissAt))
        state.devices[i].activityToken = nil
        do { try save() } catch { state = previous; throw error }
    }

    /// Move one run's targets to the durable queue before clearing the planner or starting another
    /// run. A revoked listener gets only its last authorized content, never a newer snapshot.
    private func queueActivities(ending: ActivityPlanner.Ended? = nil, scope: String? = nil, devices: [Device] = []) {
        let previous = state.changingChannels == true ? state.previousContent : state.planner.lastSent
        let eligible = Dictionary(devices.map { (Pairing.digest($0.token), $0) }, uniquingKeysWith: { a, _ in a })
        for (environment, channel) in state.channels {
            let end = devices.contains { $0.environment == environment } ? ending : nil
            queue(.init(channel: channel, environment: environment, last: end?.content ?? previous,
                        dismissAt: end?.dismissAt))
        }
        for device in state.devices where state.channels[device.environment] == nil {
            guard let token = device.activityToken else { continue }
            let end = eligible[Pairing.digest(device.token)]?.activityToken == token ? ending : nil
            guard let last = end?.content ?? previous else { continue }
            queue(.init(channel: "", environment: device.environment, last: last, activityToken: token,
                        dismissAt: end?.dismissAt))
        }
        for (id, entry) in state.listeners ?? [:] {
            let entitled = eligible[id].map { entry.matches($0, key: scope ?? "") } == true
            queue(entry, ending: entitled ? ending : nil)
        }
        state.listeners = nil
        state.channels = [:]
        state.channelStarts = nil
        state.changingChannels = nil
        state.previousContent = nil
        forgetActivityTokens()
    }

    /// During an interrupted start, the planner already describes the NEW job.
    /// Never use its data for the OLD activity, even if both jobs look identical.
    func detachActivities() throws {
        let previous = state
        queueActivities()
        state.planner = ActivityPlanner()
        do { try save() } catch { state = previous; throw error }
    }

    @discardableResult
    func flushRetirements(using sender: any PushSender, now: Date) async -> Bool {
        guard let pending = state.retiring, !pending.isEmpty else { return true }
        guard !draining else { return false }
        draining = true
        defer {
            retryAt = retryAt.filter { state.retiring?[$0.key] != nil }
            draining = false
        }
        for (id, item) in pending where now >= (retryAt[id] ?? .distantPast) {
            guard !Task.isCancelled else { return false }
            retryAt[id] = now.addingTimeInterval(30)
            if let last = item.last {
                let end = Pushes.activity(.end, content: last, at: max(now, item.timestamp ?? now), priority: 10, dismissAt: item.dismissAt ?? now)
                if let token = item.activityToken {
                    do { try await sender.send(end, toDevice: token, environment: item.environment) }
                    catch let error as APNsError where error.tokenIsGone { /* Already gone. */ }
                    catch { continue }
                    rememberClosed(token)
                    state.retiring?[id] = nil
                    try? save()
                    continue
                }
                do {
                    try await sender.broadcast(end, channelID: item.channel, environment: item.environment)
                    state.retiring?[id]?.last = nil
                    try save()
                } catch let error as APNsError where error.channelIsGone {
                    state.retiring?[id] = nil
                    try? save()
                    continue
                } catch { continue }
            }
            do {
                try await sender.deleteChannel(item.channel, environment: item.environment)
            } catch let error as APNsError where error.channelIsGone {
                // A prior delete may have completed before the connection dropped.
            } catch { continue }
            state.retiring?[id] = nil
            try? save()
        }
        return state.retiring?.isEmpty != false
    }

    @discardableResult
    func retirePrinter(using sender: any PushSender, now: Date = .now) async -> Bool {
        if !state.channels.isEmpty || state.listeners?.isEmpty == false || state.planner.active != nil
            || state.changingChannels == true {
            do { try detachActivities() } catch { return false }
        }
        // Disabled runtimes no longer have a progress loop. Transfer staged,
        // superseded and migrated handoff channels to that same durable drain.
        if let pending = state.channelEnds, !pending.isEmpty {
            let before = state
            for entry in pending {
                queue(.init(channel: entry.id, environment: entry.environment, last: entry.content,
                            dismissAt: entry.dismissAt, timestamp: entry.timestamp))
            }
            state.channelEnds = []
            do { try save() } catch { state = before; return false }
        }
        return await flushRetirements(using: sender, now: now)
    }

    public func clearActivityTokens() throws {
        forgetActivityTokens()
        try save()
    }

    public func setChannel(_ id: String?, for environment: APNsEnvironment) throws {
        state.channels[environment] = id
        state.channelStarts?[environment] = nil
        try save()
    }

    func channelsReady(_ channels: [APNsEnvironment: String], at now: Date = .now) throws {
        state.channels = channels
        state.channelStarts = channels.mapValues { _ in now }
        state.changingChannels = nil
        state.previousContent = nil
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

    /// APNs orders activity events by whole Unix seconds. Persist that order and
    /// the exact recipients of any end atomically with the planner transition.
    @discardableResult
    public func setPlanner(_ planner: ActivityPlanner, starting: Bool = false,
                           ending: ActivityPlanner.Ended? = nil, scope: String? = nil,
                           devices: [Device] = [], sendingAt now: Date? = nil) throws -> Date? {
        let previous = state
        if let now {
            let last = previous.lastActivityPush ?? previous.planner.lastProgressAt ?? .distantPast
            state.lastActivityPush = max(now, last + 1)
        }
        if let ending { queueActivities(ending: ending, scope: scope, devices: devices) }
        if starting {
            state.changingChannels = true
            state.previousContent = state.planner.lastSent
        }
        state.planner = planner
        do { try save() } catch { state = previous; throw error }
        return state.lastActivityPush
    }

    private func save() throws {
        if let closed = state.closedTokens {
            let now = Date.now
            state.closedTokens = closed.filter { $0.value > now }
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(state).write(to: url, options: .atomic)
    }
}

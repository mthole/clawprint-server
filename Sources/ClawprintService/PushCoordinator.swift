import BambuKit
import Foundation
import Logging

/// What the coordinator needs from APNs (`APNsClient`, or a fake in tests).
public protocol PushSender: Sendable {
    func send(_ push: APNsRequest, toDevice deviceToken: String, environment: APNsEnvironment) async throws
    func broadcast(_ push: APNsRequest, channelID: String, environment: APNsEnvironment) async throws
    func createChannel(environment: APNsEnvironment) async throws -> String
    func deleteChannel(_ id: String, environment: APNsEnvironment) async throws
}

extension APNsClient: PushSender {}

/// Turns events and progress into pushes to every registered phone: an alert per event, and
/// the Live Activity (started by push-to-start, updated over a broadcast channel made for that
/// print when Apple allows one, otherwise to each activity's own token).
///
/// The planner lives here and changes only between awaits, so the event consumer and the
/// progress timer can't overwrite each other's decisions; the store just persists it.
public actor PushCoordinator {
    private let sender: any PushSender
    private let store: DeviceStore
    private let logger: Logger
    private var planner: ActivityPlanner
    private var reconciled = false
    private var recovering = false
    private let direct: DirectAudience?
    private var registrations: DeviceStore { direct?.phones ?? store }
    private var additional: Bool { direct?.binding.legacy == false }
    private var nextAttempt = [String: Date]()

    // Event consumption and periodic progress must not overlap channel transitions.
    enum Input: Sendable {
        case event(PrinterEvent, PrinterSnapshot?)
        case drying(String)
        case tick(PrinterSnapshot?)
    }
    private let (inputs, incoming) = AsyncStream<Input>.makeStream(bufferingPolicy: .bufferingNewest(120))
    nonisolated func submit(_ input: Input) { incoming.yield(input) }
    func run() async {
        for await input in inputs {
            switch input {
            case .event(let event, let snapshot): await handle(event, snapshot: snapshot)
            case .drying(let unit): await dryerConfirmed(unit)
            case .tick(let snapshot):
                if let snapshot { await progress(snapshot) }
                else if await prepareDelivery(now: .now), additional {
                    await updateListeners(nil, at: .now, join: false)
                }
            }
        }
    }

    init(sender: any PushSender, store: DeviceStore, planner: ActivityPlanner, logger: Logger, direct: DirectAudience?) {
        self.sender = sender
        self.store = store
        self.planner = planner
        self.logger = logger
        self.direct = direct
    }

    private func audience() async -> (scope: String?, devices: [Device]) {
        let registered = await registrations.devices
        if let direct {
            guard let key = direct.key else { return (nil, []) }
            return (additional ? key : nil, registered.compactMap { $0.listening(to: key) })
        }
        return (nil, registered)
    }

    private func stillListening(_ target: Device, scope: String?) async -> Bool {
        guard let direct else { return true }
        let key = scope ?? "original"
        guard let current = await registrations.devices.first(where: { $0.token == target.token })?.listening(to: key),
              current.environment == target.environment,
              current.printers?[key]?.id == target.printers?[key]?.id else { return false }
        return direct.key == key
    }

    public init(sender: any PushSender, store: DeviceStore, planner: ActivityPlanner, logger: Logger) {
        self.sender = sender
        self.store = store
        self.planner = planner
        self.logger = logger
        self.direct = nil
    }

    /// After a crash between persisting a new planner and publishing its
    /// channels, retire the old delivery paths before accepting any progress.
    private func prepareDelivery(now: Date) async -> Bool {
        if await store.state.changingChannels == true {
            do { try await store.detachActivities() }
            catch { logger.error("Could not isolate interrupted Live Activities."); return false }
            planner = ActivityPlanner()
            reconciled = false
            recovering = true
            nextAttempt = [:]
        }
        await store.flushRetirements(using: sender, now: now)
        return true
    }

    public func handle(_ event: PrinterEvent, snapshot: PrinterSnapshot?, now: Date = Date()) async {
        guard await prepareDelivery(now: now) else { return }
        if event.kind == .started && snapshot != nil { recovering = false }
        let audience = await audience()
        let available = direct.map { $0.controls && $0.binding.permit($0.principal)?.edit == true } ?? true
        let alert = Pushes.alert(for: event, scope: audience.scope, controls: available, target: direct?.eventTarget)
        let pushes = snapshot.map { planner.handle(event, snapshot: $0, now: now) } ?? []
        let safe = await persist(pushes)
        let topic = AlertTopic(event)
        for device in audience.devices where device.alertOptions?.allows(topic) != false {
            guard await stillListening(device, scope: audience.scope) else { continue }
            await deliver(alert, to: device.token, environment: device.environment, dropDevice: true)
        }
        if safe { for push in pushes { await deliver(push, now: now) } }
    }

    public func dryerConfirmed(_ unit: String) async {
        let audience = await audience()
        var aps: [String: Any] = ["alert": ["title": unit + " started drying",
                                            "body": "Humidity stayed above the limit for 30 minutes."],
                                  "thread-id": "auto-dry", "sound": "default"]
        var payload: [String: Any] = [:]
        if let target = direct?.eventTarget ?? audience.scope {
            aps["thread-id"] = "dry-" + target
            aps["mutable-content"] = 1
            var event = ["kind": "drying", "target": target]
            event["scope"] = audience.scope
            payload["event"] = event
        }
        payload["aps"] = aps
        guard let bytes = try? JSONSerialization.data(withJSONObject: payload) else { return }
        let push = APNsRequest(pushType: .alert, priority: 10, collapseID: nil,
            expiration: Date.now.addingTimeInterval(900), payload: JSONObject(bytes))
        for device in audience.devices where device.alertOptions?.allows(.autoDry) != false {
            guard await stillListening(device, scope: audience.scope) else { continue }
            await deliver(push, to: device.token, environment: device.environment, dropDevice: true)
        }
    }

    public func progress(_ snapshot: PrinterSnapshot, now: Date = Date()) async {
        guard await prepareDelivery(now: now) else { return }
        var pushes: [ActivityPlanner.Push] = []
        if !reconciled {
            reconciled = true
            pushes += planner.reconcile(snapshot, now: now)
        }
        if (additional || recovering) && snapshot.isPrinting && planner.active == nil {
            // First full report or a job in progress at installation. No ordinary start alert.
            let start = PrinterEvent(kind: .started, at: now, jobName: snapshot.jobName, taskID: snapshot.taskID)
            pushes += planner.handle(start, snapshot: snapshot, now: now)
        }
        recovering = false
        pushes += planner.progress(snapshot, now: now)
        guard !pushes.isEmpty else {
            if additional { await updateListeners(nil, at: now, join: snapshot.isPrinting) }
            return
        }
        guard await persist(pushes) else { return }
        for push in pushes { await deliver(push, now: now) }
    }

    /// A phone sent tokens. One whose activity token arrived late (no channel) gets the
    /// activity's current state, or its end, straight away.
    public func registered(_ device: Device, now: Date = Date()) async {
        guard !additional, let token = device.activityToken, direct == nil || direct?.key == "original" else { return }
        let current = await store.state
        guard current.changingChannels != true, current.channels[device.environment] == nil,
              current.devices.contains(where: {
                  $0.token == device.token && $0.environment == device.environment &&
                  $0.listening(to: "original")?.activityToken == token
              }) else { return }
        if planner.active != nil, let content = planner.lastSent {
            let request = Pushes.activity(.update, content: content, at: now, priority: 10)
            await deliver(request, to: token, environment: device.environment, dropDevice: false)
        } else if let end = planner.lastEnd, end.dismissAt > now {
            do { try await store.queueLateEnd(device, ending: end) }
            catch { logger.error("Could not save the late Live Activity end."); return }
            await store.flushRetirements(using: sender, now: now)
        }
    }

    private func persist(_ pushes: [ActivityPlanner.Push]) async -> Bool {
        // One report can end the previous run and start another. Capture the end from the
        // transition itself, before the new planner replaces the old targets on disk.
        var starting = false
        var ending: ActivityPlanner.Ended?
        for push in pushes {
            switch push {
            case .start: starting = true
            case .end(let content, let dismissAt): ending = .init(content: content, dismissAt: dismissAt)
            case .update: break
            }
        }
        do {
            if let ending {
                let audience = await audience()
                try await store.setPlanner(planner, starting: starting, ending: ending,
                                           scope: audience.scope, devices: audience.devices)
            } else {
                try await store.setPlanner(planner, starting: starting)
            }
            return true
        } catch {
            planner = await store.state.planner
            reconciled = false
            recovering = true
            logger.error("Could not save the Live Activity state.")
            return false
        }
    }

    private func deliver(_ push: ActivityPlanner.Push, now: Date) async {
        if case .end = push {
            await store.flushRetirements(using: sender, now: now)
            return
        }
        if additional {
            await updateListeners(push, at: now, join: true)
            return
        }
        let devices = await audience().devices
        switch push {
        case .start(let attributes, let content, let alert):
            // A new activity: tokens from the last one are dead, and it gets channels of its own
            // (a phone that missed the last end mustn't show this print under that one's name).
            try? await store.clearActivityTokens()
            var channels: [APNsEnvironment: String] = [:]
            for environment in Set(devices.map(\.environment)) {
                channels[environment] = await newChannel(for: environment)
            }
            // Publish only this run’s fresh channels, never those being replaced.
            try? await store.channelsReady(channels)
            for device in devices {
                guard let token = device.pushToStartToken, await stillListening(device, scope: nil) else { continue }
                let request = Pushes.activity(.start, content: content, at: now, priority: 10, attributes: attributes,
                                              alert: (alert, attributes.jobName), channelID: channels[device.environment])
                await deliver(request, to: token, environment: device.environment, dropDevice: false)
            }
        case .update(let content, let priority):
            await fanOut(Pushes.activity(.update, content: content, at: now, priority: priority), devices: devices)
        case .end: break // Already handled from the durable queue.
        }
    }

    /// Additional printers get one channel per consenting phone and print. Keep
    /// device tokens only at the installation, and never fall back to a v1 token.
    private func updateListeners(_ change: ActivityPlanner.Push?, at now: Date, join: Bool) async {
        let audience = await audience()
        let scope = audience.scope ?? ""
        var listeners = await store.state.listeners ?? [:]
        let eligible = Dictionary(audience.devices.map { (Pairing.digest($0.token), $0) }, uniquingKeysWith: { a, _ in a })
        nextAttempt = nextAttempt.filter { eligible[$0.key] != nil }
        var dirty = false
        var retiring: [DirectListener] = []
        let starting: Bool
        if case .start = change { starting = true; nextAttempt = [:] } else { starting = false }
        for (id, entry) in listeners {
            if starting || eligible[id].map({ entry.matches($0, key: scope) }) != true || now.timeIntervalSince(entry.started) > 7.8 * 3600 {
                retiring.append(entry)
                listeners[id] = nil
                dirty = true
                continue
            }
            guard let phone = eligible[id], await stillListening(phone, scope: scope) else { continue }
            switch change {
            case .update(let content, let priority):
                do {
                    try await sender.broadcast(Pushes.activity(.update, content: content, at: now, priority: priority),
                                               channelID: entry.channel, environment: entry.environment)
                    listeners[id]?.last = content
                    dirty = true
                } catch let error as APNsError where error.channelIsGone {
                    listeners[id] = nil
                    dirty = true
                } catch { logger.warning("Could not broadcast printer progress.") }
            default: break
            }
        }
        if join, let attributes = planner.active, let content = planner.lastSent {
            for (id, device) in eligible where listeners[id] == nil {
                guard let token = device.pushToStartToken, let consent = device.printers?[scope]?.id,
                      now >= (nextAttempt[id] ?? .distantPast), await stillListening(device, scope: scope) else { continue }
                nextAttempt[id] = now.addingTimeInterval(180)
                // A failed broadcast setup cannot reuse another printer's per-activity token.
                guard let channel = try? await sender.createChannel(environment: device.environment) else { continue }
                guard await stillListening(device, scope: scope) else {
                    try? await sender.deleteChannel(channel, environment: device.environment)
                    continue
                }
                let payload = Pushes.activity(.start, content: content, at: now, priority: 10, attributes: attributes,
                    alert: ("Print in progress", attributes.jobName), channelID: channel, scope: scope)
                do {
                    try await sender.send(payload, toDevice: token, environment: device.environment)
                } catch {
                    if let problem = error as? APNsError, problem.tokenIsGone { try? await registrations.dropToken(token) }
                    try? await sender.deleteChannel(channel, environment: device.environment)
                    continue
                }
                listeners[id] = DirectListener(scope: scope, consent: consent, environment: device.environment,
                    channel: channel, job: attributes.jobName, task: planner.activeTaskID, started: now, last: content)
                nextAttempt[id] = nil
                dirty = true
            }
        }
        if dirty || starting {
            do { try await store.listeners(listeners, retiring: retiring, starting: starting) }
            catch { logger.error("Could not persist the printer’s Live Activities."); return }
            if !retiring.isEmpty { await store.flushRetirements(using: sender, now: now) }
        }
    }

    /// Broadcast once per environment with a channel; per-activity tokens where there is none.
    private func fanOut(_ request: APNsRequest, devices: [Device]) async {
        var channels = await store.state.channels
        for environment in Set(devices.map(\.environment)) {
            guard let id = channels[environment] else { continue }
            do {
                try await sender.broadcast(request, channelID: id, environment: environment)
            } catch let error as APNsError where error.channelIsGone {
                logger.warning("the \(environment) channel is gone (\(error)); using activity tokens")
                channels[environment] = nil
                try? await store.setChannel(nil, for: environment)
            } catch {
                logger.error("broadcast to \(environment) channel failed: \(error)")
            }
        }
        for device in devices where channels[device.environment] == nil {
            guard let token = device.activityToken else { continue }
            await deliver(request, to: token, environment: device.environment, dropDevice: false)
        }
    }

    /// A fresh broadcast channel for a new print, replacing (and deleting) the last one. Nil
    /// when Apple refuses (Broadcast Capability not enabled for the App ID yet.
    private func newChannel(for environment: APNsEnvironment) async -> String? {
        if let old = await store.state.channels[environment] {
            try? await sender.deleteChannel(old, environment: environment)
        }
        do {
            let id = try await sender.createChannel(environment: environment)
            return id
        } catch {
            logger.warning("no Live Activity channel (\(error)); using per-activity tokens")
            return nil
        }
    }

    private func deliver(_ request: APNsRequest, to token: String, environment: APNsEnvironment, dropDevice: Bool) async {
        do {
            try await sender.send(request, toDevice: token, environment: environment)
        } catch let error as APNsError where error.tokenIsGone {
            logger.notice("dropping a token APNs rejected: \(error)")
            if dropDevice { try? await registrations.expire(token: token) } else { try? await registrations.dropToken(token) }
        } catch {
            logger.error("push failed: \(error)")
        }
    }
}

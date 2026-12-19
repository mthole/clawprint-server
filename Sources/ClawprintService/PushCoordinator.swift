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
/// Serialize event and timer deliveries, including their APNs awaits. A finish during
/// a handoff must reach the new channel even if the old channel is still being retired.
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
                else { await noReport(now: .now) }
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

    // A failed broadcast must not hide a refill request until the next
    // eight-minute refresh. Retry only the latest frame, on the original
    // delivery path, with its original timestamp and stale date.
    private enum Destination: Hashable {
        case channel(APNsEnvironment, String)
        case token(APNsEnvironment, String)
    }
    private struct Retry {
        var request: APNsRequest
        var due: Date
        var delay: TimeInterval
        var deadline: Date
    }
    private var pending: [Destination: Retry] = [:]

    private func due(_ destination: Destination, at now: Date) -> APNsRequest? {
        guard let retry = pending[destination], retry.due <= now else { return nil }
        guard now < retry.deadline else { pending[destination] = nil; return nil }
        return retry.request
    }

    private func deferUpdate(_ request: APNsRequest, for destination: Destination, at now: Date) {
        let last = pending[destination]
        let delay = min(120, (last?.delay ?? 5) * 2)
        pending[destination] = Retry(request: request, due: now + delay, delay: delay,
                                     deadline: last?.deadline ?? now + 600)
    }

    func noReport(now: Date) async {
        await beginDelivery()
        defer { finishDelivery() }
        guard await prepareDelivery(now: now) else { return }
        if additional {
            await updateListeners(nil, at: now, join: false)
        } else if !pending.isEmpty, planner.lastSent?.attention == .offline {
            await fanOut(nil, devices: await audience().devices, at: now)
        }
    }

    private var retryStart: [APNsEnvironment: Date] = [:]
    private var retryEnd: [String: Date] = [:]
    private var delivering = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    private func beginDelivery() async {
        if !delivering { delivering = true; return }
        await withCheckedContinuation { waiting.append($0) }
    }

    private func finishDelivery() {
        if waiting.isEmpty { delivering = false }
        else { waiting.removeFirst().resume() }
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
            pending.removeAll()
            reconciled = false
            recovering = true
            nextAttempt = [:]
        }
        await store.flushRetirements(using: sender, now: now)
        await flushChannelEnds(at: now)
        return true
    }

    public func handle(_ event: PrinterEvent, snapshot: PrinterSnapshot?, now: Date = Date()) async {
        await beginDelivery()
        defer { finishDelivery() }
        guard await prepareDelivery(now: now) else { return }
        if event.kind == .started && snapshot != nil { recovering = false }
        let audience = await audience()
        let available = direct.map { $0.controls && $0.binding.permit($0.principal)?.edit == true } ?? true
        let alert = Pushes.alert(for: event, scope: audience.scope, controls: available, target: direct?.eventTarget)
        let pushes = snapshot.map { planner.handle(event, snapshot: $0, now: now) } ?? []
        let stamp = await persist(pushes, at: now)
        let topic = AlertTopic(event)
        for device in audience.devices where device.alertOptions?.allows(topic) != false {
            guard await stillListening(device, scope: audience.scope) else { continue }
            await deliver(alert, to: device.token, environment: device.environment, dropDevice: true)
        }
        if let stamp { for push in pushes { await deliver(push, now: stamp) } }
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
        await beginDelivery()
        defer { finishDelivery() }
        guard await prepareDelivery(now: now) else { return }
        let previousTask = planner.activeTaskID, previousAttributes = planner.active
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
        if !pushes.isEmpty {
            guard let stamp = await persist(pushes, at: now) else { return }
            for push in pushes { await deliver(push, now: stamp) }
        } else {
            if previousTask != planner.activeTaskID || previousAttributes != planner.active {
                do { try await store.setPlanner(planner) }
                catch { logger.error("Unable to persist updated print identity") }
            }
            let sameRun = snapshot.isPrinting && planner.matchesRun(snapshot)
            if additional {
                await updateListeners(nil, at: now, join: sameRun)
            } else if sameRun, !pending.isEmpty {
                await fanOut(nil, devices: await audience().devices, at: now)
            }
        }
        if !additional { await continueLongPrint(snapshot, now: now) }
    }

    private func needsHandoff(started: Date, now: Date, content: PrintActivityAttributes.ContentState) -> Bool {
        let lifetimeLeft = 8 * 3600 - now.timeIntervalSince(started)
        guard lifetimeLeft <= 15 * 60 else { return false }
        if content.phase == .printing, let end = content.endsAt, end > now,
           end.timeIntervalSince(now) + 120 < lifetimeLeft { return false }
        return true
    }

    // A fresh, matching printer report is required on every attempt. Leave 15 minutes
    // for a retry before ActivityKit's 8-hour limit. Pauses have no reliable ETA.
    private func continueLongPrint(_ snapshot: PrinterSnapshot, now: Date) async {
        guard snapshot.isPrinting, let attributes = planner.active else { return }
        let state = await store.state
        if state.channels.keys.contains(where: { state.channelStarts?[$0] == nil }) {
            do { try await store.dateExistingChannels(at: now) }
            catch { logger.error("Couldn't date existing Live Activity channels") }
        }
        for env in APNsEnvironment.allCases {
            guard let old = state.channel(for: snapshot, environment: env),
                  let started = state.channelStarts?[env],
                  now >= (retryStart[env] ?? .distantPast) else { continue }
            let lifetimeLeft = 8 * 3600 - now.timeIntervalSince(started)
            guard lifetimeLeft <= 15 * 60 else { continue }
            if snapshot.gcodeState == .running, let minutes = snapshot.remainingMinutes,
               minutes >= 0, Double(minutes) * 60 + 120 < lifetimeLeft { continue }
            let eligible = await audience().devices.filter { $0.environment == env && $0.pushToStartToken != nil }
            guard !eligible.isEmpty else { continue }
            retryStart[env] = now + 120
            let candidate: String
            do { candidate = try await sender.createChannel(environment: env) }
            catch {
                logger.warning("Live Activity continuation channel unavailable in \(env), will retry")
                continue
            }
            guard !candidate.isEmpty, candidate != old else { continue }
            let paused = snapshot.gcodeState == .pause
            let content = planner.current(snapshot, now: now)
            // Only ActivityKit starts. No new printer event, audible alert or accounting run.
            var request = Pushes.activity(.start, content: content, at: now, priority: 10, attributes: attributes,
                alert: (paused ? "Print still paused" : "Print continuing", attributes.jobName), channelID: candidate,
                taskID: planner.activeTaskID)
            request.expiration = now + 120
            do { try await store.stageReplacement(candidate, for: env, at: now, content: content) }
            catch {
                try? await sender.deleteChannel(candidate, environment: env)
                logger.error("Couldn't stage Live Activity continuation")
                continue
            }
            var accepted = false
            var attempted = Set<String>()
            for phone in eligible {
                guard await stillListening(phone, scope: nil),
                      let current = await registrations.devices.first(where: { $0.token == phone.token && $0.environment == env }),
                      let token = current.pushToStartToken, attempted.insert(token).inserted else { continue }
                if await deliver(request, to: token, environment: env, dropDevice: false) { accepted = true }
            }
            if accepted {
                do {
                    if try await store.replaceChannel(old, with: candidate, for: env, at: now) {
                        retryStart[env] = nil
                        logger.notice("Live Activity continuation accepted in \(env)")
                    }
                } catch {
                    logger.error("Couldn't persist Live Activity continuation in \(env)")
                }
            } else {
                logger.warning("No Live Activity continuation accepted in \(env), keeping original channel")
            }
            // Even if a start timed out, the phone may have received it. End
            // whichever channel is no longer authoritative before deleting it.
            await flushChannelEnds(at: now)
        }
    }

    private func flushChannelEnds(at now: Date) async {
        let state = await store.state
        for entry in state.channelEnds ?? [] {
            let env = entry.environment
            guard now >= (retryEnd[entry.id] ?? .distantPast) else { continue }
            let age = now.timeIntervalSince(entry.timestamp)
            guard entry.content != nil || age >= 3600 else { continue }
            retryEnd[entry.id] = now + 120
            do {
                let current = state.channels[env] == entry.id
                if let content = entry.content, age < 5 * 3600 {
                    let end = Pushes.activity(.end, content: content, at: max(now, entry.timestamp),
                                              priority: 10, dismissAt: entry.dismissAt)
                    try await sender.broadcast(end, channelID: entry.id, environment: env)
                    // The current channel is deleted when the next print starts.
                    // Leave old channels an hour to deliver the cached dismissal.
                    try await store.resolve(entry, removeFromQueue: current)
                } else {
                    if !current { try await sender.deleteChannel(entry.id, environment: env) }
                    try await store.resolve(entry, removeFromQueue: true)
                }
                retryEnd[entry.id] = nil
            } catch let error as APNsError where error.channelIsGone {
                if state.channels[env] == entry.id { try? await store.setChannel(nil, for: env) }
                try? await store.resolve(entry, removeFromQueue: true)
                retryEnd[entry.id] = nil
            } catch {
                logger.warning("Live Activity end pending in \(env), will retry")
            }
        }
    }

    /// A phone sent tokens. One whose activity token arrived late (no channel) gets the
    /// activity's current state, or its end, straight away.
    public func registered(_ device: Device, now: Date = Date()) async {
        guard !additional, let token = device.activityToken else { return }
        // Queue behind any in-flight start, end or status change. Validate
        // ownership after waiting, as the token may now belong to an old job.
        await beginDelivery()
        defer { finishDelivery() }
        guard direct == nil || direct?.key == "original" else { return }
        let current = await store.state
        guard current.changingChannels != true, current.channels[device.environment] == nil,
              current.devices.contains(where: {
                  $0.token == device.token && $0.environment == device.environment &&
                  $0.listening(to: "original")?.activityToken == token
              }) else { return }
        if planner.active != nil, let content = planner.lastSent {
            let request = Pushes.activity(.update, content: content, at: now, priority: 10)
            await updateToken(token, environment: device.environment, update: request, at: now)
        } else if let end = planner.lastEnd, end.dismissAt > now {
            do { try await store.queueLateEnd(device, ending: end) }
            catch { logger.error("Could not save the late Live Activity end."); return }
            await store.flushRetirements(using: sender, now: now)
        }
    }

    private func persist(_ pushes: [ActivityPlanner.Push], at now: Date) async -> Date? {
        guard !pushes.isEmpty else { return now }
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
            let recipients = await audience()
            return try await store.setPlanner(planner, starting: starting, ending: ending,
                scope: recipients.scope, devices: recipients.devices, sendingAt: now)
        } catch {
            planner = await store.state.planner
            reconciled = false
            recovering = true
            logger.error("Could not save the Live Activity state.")
            return nil
        }
    }

    private func deliver(_ push: ActivityPlanner.Push, now: Date) async {
        // Any newer frame, start or end supersedes every outstanding update.
        pending.removeAll()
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
            retryStart.removeAll()
            try? await store.channelsReady(channels, at: now)
            for device in devices {
                guard let token = device.pushToStartToken, await stillListening(device, scope: nil) else { continue }
                let request = Pushes.activity(.start, content: content, at: now, priority: 10, attributes: attributes,
                                              alert: (alert, attributes.jobName), channelID: channels[device.environment],
                                              taskID: planner.activeTaskID)
                await deliver(request, to: token, environment: device.environment, dropDevice: false)
            }
        case .update(let content, let priority):
            await fanOut(Pushes.activity(.update, content: content, at: now, priority: priority), devices: devices, at: now)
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
            if starting || eligible[id].map({ entry.matches($0, key: scope) }) != true {
                retiring.append(entry)
                listeners[id] = nil
                dirty = true
                continue
            }
            guard let phone = eligible[id], await stillListening(phone, scope: scope) else { continue }
            let target = Destination.channel(entry.environment, entry.channel)
            let request: APNsRequest?
            if case .update(let content, let priority) = change {
                request = Pushes.activity(.update, content: content, at: now, priority: priority)
            } else {
                request = join || planner.lastSent?.attention == .offline ? due(target, at: now) : nil
            }
            guard let request, let content = planner.lastSent else { continue }
            do {
                try await sender.broadcast(request, channelID: entry.channel, environment: entry.environment)
                pending[target] = nil
                listeners[id]?.last = content
                dirty = true
            } catch let error as APNsError where error.channelIsGone {
                pending[target] = nil
                listeners[id] = nil
                dirty = true
            } catch {
                deferUpdate(request, for: target, at: now)
                logger.warning("Could not broadcast printer progress.")
            }
        }
        if join, let attributes = planner.active, let content = planner.lastSent {
            for (id, device) in eligible {
                let previous = listeners[id]
                if let previous, !needsHandoff(started: previous.started, now: now, content: content) { continue }
                guard let token = device.pushToStartToken, let consent = device.printers?[scope]?.id,
                      now >= (nextAttempt[id] ?? .distantPast), await stillListening(device, scope: scope) else { continue }
                nextAttempt[id] = now.addingTimeInterval(180)
                // A failed broadcast setup cannot reuse another printer's per-activity token.
                guard let channel = try? await sender.createChannel(environment: device.environment) else { continue }
                guard await stillListening(device, scope: scope) else {
                    try? await sender.deleteChannel(channel, environment: device.environment)
                    continue
                }
                let title = previous == nil ? "Print in progress" : "Print continuing"
                var payload = Pushes.activity(.start, content: content, at: now, priority: 10, attributes: attributes,
                    alert: (title, attributes.jobName), channelID: channel, taskID: planner.activeTaskID, scope: scope)
                payload.expiration = now + 120
                do { try await store.stageReplacement(channel, for: device.environment, at: now, content: content) }
                catch {
                    try? await sender.deleteChannel(channel, environment: device.environment)
                    continue
                }
                guard await stillListening(device, scope: scope),
                      await deliver(payload, to: token, environment: device.environment, dropDevice: false),
                      await stillListening(device, scope: scope) else { continue }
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
        await flushChannelEnds(at: now)
    }

    /// Broadcast once per environment with a channel; per-activity tokens where there is none.
    private func fanOut(_ update: APNsRequest?, devices: [Device], at now: Date) async {
        var channels = await store.state.channels
        for environment in Set(devices.map(\.environment)) {
            guard let id = channels[environment] else { continue }
            let target = Destination.channel(environment, id)
            guard let request = update ?? due(target, at: now) else { continue }
            do {
                try await sender.broadcast(request, channelID: id, environment: environment)
                pending[target] = nil
            } catch let error as APNsError where error.channelIsGone {
                pending[target] = nil
                logger.warning("the \(environment) channel is gone (\(error)); using activity tokens")
                channels[environment] = nil
                try? await store.setChannel(nil, for: environment)
            } catch {
                deferUpdate(request, for: target, at: now)
                logger.error("broadcast to \(environment) channel failed: \(error)")
            }
        }
        for device in devices where channels[device.environment] == nil {
            guard let token = device.activityToken else { continue }
            await updateToken(token, environment: device.environment, update: update, at: now)
        }
    }

    private func updateToken(_ token: String, environment: APNsEnvironment, update: APNsRequest?, at now: Date) async {
        let target = Destination.token(environment, token)
        guard let request = update ?? due(target, at: now) else { return }
        if await deliver(request, to: token, environment: environment, dropDevice: false) {
            pending[target] = nil
        } else {
            deferUpdate(request, for: target, at: now)
        }
    }

    /// A fresh broadcast channel for a new print, replacing (and deleting) the last one. Nil
    /// when Apple refuses (Broadcast Capability not enabled for the App ID yet.
    private func newChannel(for environment: APNsEnvironment) async -> String? {
        let state = await store.state
        if let old = state.channels[environment],
           state.channelEnds?.contains(where: { $0.id == old && $0.environment == environment }) != true {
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

    @discardableResult
    private func deliver(_ request: APNsRequest, to token: String, environment: APNsEnvironment, dropDevice: Bool) async -> Bool {
        do {
            try await sender.send(request, toDevice: token, environment: environment)
            return true
        } catch let error as APNsError where error.tokenIsGone {
            logger.notice("dropping a token APNs rejected: \(error)")
            if dropDevice { try? await registrations.expire(token: token) } else { try? await registrations.dropToken(token) }
        } catch {
            logger.error("push failed: \(error)")
        }
        return false
    }
}

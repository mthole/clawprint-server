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
    }

    public func handle(_ event: PrinterEvent, snapshot: PrinterSnapshot?, now: Date = Date()) async {
        await beginDelivery()
        defer { finishDelivery() }
        let isolated = await isolateInterruptedStart(at: now)
        let alert = Pushes.alert(for: event)
        let pushes = snapshot.map { planner.handle(event, snapshot: $0, now: now) } ?? []
        let stamp = pushes.isEmpty || !isolated ? now : await persist(at: now, starting: event.kind == .started)
        let topic = AlertTopic(event)
        for device in await store.devices where device.alertOptions?.allows(topic) != false {
            await deliver(alert, to: device.token, environment: device.environment, dropDevice: true)
        }
        if isolated { for push in pushes { await deliver(push, now: stamp) } }
    }

    private func isolateInterruptedStart(at now: Date) async -> Bool {
        do {
            try await store.isolateInterruptedStart(at: now)
            return true
        } catch {
            logger.error("Unable to isolate interrupted Live Activity setup")
            return false
        }
    }

    public func dryerConfirmed(_ unit: String) async {
        let aps: [String: Any] = ["alert": ["title": unit + " started drying",
                                            "body": "Humidity stayed above the limit for 30 minutes."],
                                  "thread-id": "auto-dry", "sound": "default"]
        guard let bytes = try? JSONSerialization.data(withJSONObject: ["aps": aps]) else { return }
        let push = APNsRequest(pushType: .alert, priority: 10, collapseID: nil,
            expiration: Date.now.addingTimeInterval(900), payload: JSONObject(bytes))
        for device in await store.devices where device.alertOptions?.allows(.autoDry) != false {
            await deliver(push, to: device.token, environment: device.environment, dropDevice: true)
        }
    }

    public func progress(_ snapshot: PrinterSnapshot, now: Date = Date()) async {
        await beginDelivery()
        defer { finishDelivery() }
        guard await isolateInterruptedStart(at: now) else { return }
        let previousTask = planner.activeTaskID, previousAttributes = planner.active
        var pushes: [ActivityPlanner.Push] = []
        if !reconciled {
            reconciled = true
            pushes += planner.reconcile(snapshot, now: now)
        }
        pushes += planner.progress(snapshot, now: now)
        if let attributes = planner.active, snapshot.isPrinting, planner.matchesRun(snapshot),
           let content = planner.lastSent, await store.state.changingChannels == true {
            // No duplicate print event. Complete only the interrupted ActivityKit start.
            pushes = [.start(attributes, content, alert: "Print continuing")]
        }
        if !pushes.isEmpty {
            let stamp = await persist(at: now)
            for push in pushes { await deliver(push, now: stamp) }
        } else if previousTask != planner.activeTaskID || previousAttributes != planner.active {
            do { try await store.setPlanner(planner) }
            catch { logger.error("Unable to persist updated print identity") }
        }
        await flushChannelEnds(at: now)
        await continueLongPrint(snapshot, now: now)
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
            let eligible = state.devices.filter { $0.environment == env && $0.pushToStartToken != nil }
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
            var content = PrintActivityAttributes.ContentState(snapshot, now: now,
                note: paused ? planner.lastSent?.note : nil)
            if snapshot.percent == nil, let last = planner.lastSent { content.percent = last.percent }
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
                guard let current = await store.devices.first(where: { $0.token == phone.token && $0.environment == env }),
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
        let registry = await store.state
        guard let token = device.activityToken, registry.changingChannels != true,
              registry.channels[device.environment] == nil else { return }
        let request: APNsRequest
        if planner.active != nil, let content = planner.lastSent {
            request = Pushes.activity(.update, content: content, at: now, priority: 10)
        } else if let end = planner.lastEnd, end.dismissAt > now {
            request = Pushes.activity(.end, content: end.content, at: now, priority: 10, dismissAt: end.dismissAt)
        } else {
            return
        }
        await deliver(request, to: token, environment: device.environment, dropDevice: false)
    }

    private func persist(at now: Date, starting: Bool = false) async -> Date {
        do { return try await store.setPlanner(planner, starting: starting, sendingAt: now) ?? now }
        catch {
            logger.error("Couldn't save Live Activity state")
            return now
        }
    }

    private func deliver(_ push: ActivityPlanner.Push, now: Date) async {
        let devices = await store.devices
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
                guard let token = device.pushToStartToken else { continue }
                let request = Pushes.activity(.start, content: content, at: now, priority: 10, attributes: attributes,
                                              alert: (alert, attributes.jobName), channelID: channels[device.environment],
                                              taskID: planner.activeTaskID)
                await deliver(request, to: token, environment: device.environment, dropDevice: false)
            }
        case .update(let content, let priority):
            await fanOut(Pushes.activity(.update, content: content, at: now, priority: priority), devices: devices)
        case .end(let content, let dismissAt):
            let pending = await store.state.channelEnds
            let queued = planner.active == nil && pending?.contains { $0.timestamp == now } == true
            if queued { await flushChannelEnds(at: now) }
            await fanOut(Pushes.activity(.end, content: content, at: now, priority: 10, dismissAt: dismissAt),
                         devices: devices, broadcast: !queued)
        }
    }

    /// Broadcast once per environment with a channel; per-activity tokens where there is none.
    private func fanOut(_ request: APNsRequest, devices: [Device], broadcast: Bool = true) async {
        var channels = await store.state.channels
        for environment in Set(devices.map(\.environment)) where broadcast {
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
        let state = await store.state
        if let old = state.channels[environment],
           state.channelEnds?.contains(where: { $0.id == old && $0.environment == environment }) != true {
            try? await sender.deleteChannel(old, environment: environment)
        }
        do {
            let id = try await sender.createChannel(environment: environment)
            try? await store.setChannel(id, for: environment)
            return id
        } catch {
            logger.warning("no Live Activity channel (\(error)); using per-activity tokens")
            try? await store.setChannel(nil, for: environment)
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
            if dropDevice { try? await store.remove(token: token) } else { try? await store.dropToken(token) }
        } catch {
            logger.error("push failed: \(error)")
        }
        return false
    }
}

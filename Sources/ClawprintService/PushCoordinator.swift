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

    public init(sender: any PushSender, store: DeviceStore, planner: ActivityPlanner, logger: Logger) {
        self.sender = sender
        self.store = store
        self.planner = planner
        self.logger = logger
    }

    public func handle(_ event: PrinterEvent, snapshot: PrinterSnapshot?, now: Date = Date()) async {
        let alert = Pushes.alert(for: event)
        let pushes = snapshot.map { planner.handle(event, snapshot: $0, now: now) } ?? []
        await persist(starting: event.kind == .started && snapshot != nil)
        let topic = AlertTopic(event)
        for device in await store.devices where device.alertOptions?.allows(topic) != false {
            await deliver(alert, to: device.token, environment: device.environment, dropDevice: true)
        }
        for push in pushes { await deliver(push, now: now) }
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
        var pushes: [ActivityPlanner.Push] = []
        if !reconciled {
            reconciled = true
            pushes += planner.reconcile(snapshot, now: now)
        }
        pushes += planner.progress(snapshot, now: now)
        guard !pushes.isEmpty else { return }
        await persist()
        for push in pushes { await deliver(push, now: now) }
    }

    /// A phone sent tokens. One whose activity token arrived late (no channel) gets the
    /// activity's current state, or its end, straight away.
    public func registered(_ device: Device, now: Date = Date()) async {
        guard let token = device.activityToken, await store.state.channels[device.environment] == nil else { return }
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

    private func persist(starting: Bool = false) async {
        do { try await store.setPlanner(planner, starting: starting) } catch { logger.error("couldn't save the Live Activity state: \(error)") }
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
            try? await store.channelsReady(channels)
            for device in devices {
                guard let token = device.pushToStartToken else { continue }
                let request = Pushes.activity(.start, content: content, at: now, priority: 10, attributes: attributes,
                                              alert: (alert, attributes.jobName), channelID: channels[device.environment])
                await deliver(request, to: token, environment: device.environment, dropDevice: false)
            }
        case .update(let content, let priority):
            await fanOut(Pushes.activity(.update, content: content, at: now, priority: priority), devices: devices)
        case .end(let content, let dismissAt):
            await fanOut(Pushes.activity(.end, content: content, at: now, priority: 10, dismissAt: dismissAt), devices: devices)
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
            try? await store.setChannel(id, for: environment)
            return id
        } catch {
            logger.warning("no Live Activity channel (\(error)); using per-activity tokens")
            try? await store.setChannel(nil, for: environment)
            return nil
        }
    }

    private func deliver(_ request: APNsRequest, to token: String, environment: APNsEnvironment, dropDevice: Bool) async {
        do {
            try await sender.send(request, toDevice: token, environment: environment)
        } catch let error as APNsError where error.tokenIsGone {
            logger.notice("dropping a token APNs rejected: \(error)")
            if dropDevice { try? await store.remove(token: token) } else { try? await store.dropToken(token) }
        } catch {
            logger.error("push failed: \(error)")
        }
    }
}

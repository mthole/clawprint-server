import BambuKit
import Foundation
import Logging
import Testing
@testable import ClawprintService

actor FakeSender: PushSender {
    struct Sent: Equatable { var kind: String; var target: String; var request: APNsRequest }
    var sent: [Sent] = []
    var channelError: APNsError? = APNsError(status: 400, reason: "BroadcastFeatureNotEnabled")
    var dead: Set<String> = []

    private var holdStart = false
    private var pendingStart: CheckedContinuation<Void, Never>?
    private var rejectBroadcast = false
    var isWaiting: Bool { pendingStart != nil }
    func holdNextStart() { holdStart = true }
    func releaseStart() {
        holdStart = false
        pendingStart?.resume()
        pendingStart = nil
    }
    func failNextBroadcast() { rejectBroadcast = true }
    func setChannelUnavailable() { channelError = APNsError(status: 503, reason: "ServiceUnavailable") }
    func setChannelWorks() { channelError = nil }
    func kill(_ token: String) { dead.insert(token) }

    func send(_ push: APNsRequest, toDevice deviceToken: String, environment: APNsEnvironment) async throws {
        if holdStart, (push.payload.dictionary["aps"] as? [String: Any])?["event"] as? String == "start" {
            holdStart = false
            await withCheckedContinuation { pendingStart = $0 }
        }
        if dead.contains(deviceToken) { throw APNsError(status: 410, reason: "Unregistered") }
        sent.append(Sent(kind: "device", target: deviceToken, request: push))
    }
    func broadcast(_ push: APNsRequest, channelID: String, environment: APNsEnvironment) async throws {
        if rejectBroadcast {
            rejectBroadcast = false
            throw APNsError(status: 503, reason: "ServiceUnavailable")
        }
        sent.append(Sent(kind: "broadcast", target: channelID, request: push))
    }
    var channelsMade = 0
    var deleted: [String] = []
    func createChannel(environment: APNsEnvironment) async throws -> String {
        if let channelError { throw channelError }
        channelsMade += 1
        return "chan-\(environment.rawValue)-\(channelsMade)"
    }
    func deleteChannel(_ id: String, environment: APNsEnvironment) async throws { deleted.append(id) }
}

@Suite struct PushTests {
    let t0 = Date(timeIntervalSince1970: 1_797_440_000)

    func snapshot(_ state: GcodeState, layer: Int = 10, percent: Int = 5) throws -> PrinterSnapshot {
        var s = PrinterState()
        s.apply(try printingFixture())
        var snap = s.snapshot
        snap.gcodeState = state
        snap.layer = layer
        snap.percent = percent
        return snap
    }

    func event(_ kind: PrinterEvent.Kind, detail: String? = nil, code: String? = nil) -> PrinterEvent {
        PrinterEvent(kind: kind, at: t0, jobName: "Box", layer: 10, totalLayers: 100, detail: detail, code: code)
    }

    @Test func recoveryOnlyForMatchingRunAndEnvironment() throws {
        var s = try snapshot(.running)
        s.jobName = "Box"
        s.taskID = "42"
        var started = event(.started)
        started.taskID = "42"
        var state = DeviceStore.State()
        state.channels[.sandbox] = "test-channel"
        #expect(state.channel(for: s, environment: .sandbox) == nil)
        _ = state.planner.handle(started, snapshot: s, now: t0)
        #expect(state.channel(for: s, environment: .sandbox) == "test-channel")
        #expect(state.channel(for: s, environment: .production) == nil)
        state.changingChannels = true
        #expect(state.channel(for: s, environment: .sandbox) == nil)
        state.changingChannels = false
        s.taskID = "43"
        #expect(state.channel(for: s, environment: .sandbox) == nil)
        s.taskID = nil
        s.jobName = "Another print"
        #expect(state.channel(for: s, environment: .sandbox) == nil)
        s.jobName = "Box"
        s.gcodeState = .finish
        #expect(state.channel(for: s, environment: .sandbox) == nil)
    }

    @Test func alertPayloads() {
        let paused = Pushes.alert(for: event(.paused, detail: "Filament ran out."))
        let aps = paused.payload.dictionary["aps"] as? [String: Any]
        #expect(paused.pushType == .alert)
        #expect(paused.priority == 10)
        #expect(aps?["interruption-level"] as? String == "time-sensitive")
        #expect(aps?["category"] as? String == "PRINT_PAUSED")
        #expect(aps?["thread-id"] as? String == "print-Box")
        #expect(aps?["mutable-content"] as? Int == 1)
        #expect((aps?["alert"] as? [String: Any])?["subtitle"] as? String == "Box")
        #expect(paused.collapseID?.hasPrefix("paused-") == true)
        #expect(paused.collapseID?.utf8.count == 23) // ASCII, well under APNs' 64 bytes
        #expect(Pushes.alert(for: PrinterEvent(kind: .paused, at: t0, jobName: String(repeating: "日本", count: 40))).collapseID?.utf8.count == 23)

        let canceled = Pushes.alert(for: event(.canceled))
        #expect(canceled.priority == 5)
        #expect((canceled.payload.dictionary["aps"] as? [String: Any])?["interruption-level"] as? String == "passive")
        #expect((canceled.payload.dictionary["aps"] as? [String: Any])?["mutable-content"] == nil)
        #expect(Pushes.alert(for: event(.hmsWarning, code: "0300_0100_0001_0001")).collapseID == "hms-0300_0100_0001_0001")
        #expect((Pushes.alert(for: event(.firstLayerDone)).payload.dictionary["aps"] as? [String: Any])?["category"] as? String == "PRINT_RUNNING")
    }

    @Test func alertNamesTheEventAndPrint() {
        let e = PrinterEvent(kind: .paused, at: t0, jobName: "Box", taskID: "4242")
        let info = Pushes.alert(for: e).payload.dictionary["event"] as? [String: Any]
        #expect(info?["id"] as? String == e.id)
        #expect(info?["taskID"] as? String == "4242")
        #expect(Pushes.alert(for: e).payload.dictionary["snapshot"] == nil) // the extension builds the URL itself
    }

    @Test func activityPushesExpire() {
        let content = PrintActivityAttributes.ContentState(phase: .printing, percent: 40)
        #expect(Pushes.activity(.update, content: content, at: t0, priority: 5).expiration == t0 + 3600)
    }

    @Test func plannerRefreshesBeforeGoingStale() throws {
        var p = ActivityPlanner()
        _ = p.handle(event(.started), snapshot: try snapshot(.running, layer: 5), now: t0)
        #expect(p.progress(try snapshot(.pause, layer: 5), now: t0 + 30).count == 1) // phase change
        #expect(p.progress(try snapshot(.pause, layer: 5), now: t0 + 300).isEmpty)
        #expect(p.progress(try snapshot(.pause, layer: 5), now: t0 + 30 + 8 * 60).count == 1) // refresh
    }

    @Test func plannerEndsAnActivityLeftFromBeforeARestart() throws {
        var p = ActivityPlanner()
        _ = p.handle(PrinterEvent(kind: .started, at: t0, jobName: "Box", taskID: "A"), snapshot: try snapshot(.running), now: t0)
        var other = try snapshot(.running)
        other.taskID = "B"
        var restarted = p // as loaded from state.json
        guard case .end(let content, _) = restarted.reconcile(other, now: t0 + 3600).first else { Issue.record("no end"); return }
        #expect(content.note != nil)
        #expect(restarted.active == nil)
        #expect(restarted.progress(other, now: t0 + 3700).isEmpty) // B's progress doesn't go to A's activity

        // From an older state file, without the task id: the job name decides.
        var old = ActivityPlanner()
        _ = old.handle(PrinterEvent(kind: .started, at: t0, jobName: "Box"), snapshot: try snapshot(.running), now: t0)
        var renamed = try snapshot(.running)
        renamed.jobName = "Lid"
        guard case .end(let replaced, _) = old.reconcile(renamed, now: t0 + 60).first else { Issue.record("no end"); return }
        #expect(replaced.phase == .canceled)
        #expect(replaced.endsAt == nil)

        var same = try snapshot(.running)
        same.taskID = "A"
        #expect(p.reconcile(same, now: t0 + 60).isEmpty)
        guard case .end(let done, _) = p.reconcile(try snapshot(.finish), now: t0 + 60).first else { Issue.record("no end"); return }
        #expect(done.phase == .finished)
    }


    @Test func activityPayloadUsesActivityKitDates() throws {
        let end = Date(timeIntervalSinceReferenceDate: 1000)
        let content = PrintActivityAttributes.ContentState(phase: .printing, percent: 40, endsAt: end)
        let start = Pushes.activity(.start, content: content, at: t0, priority: 10,
                                    attributes: .init(jobName: "Box"), alert: ("Print started", "Box"))
        let aps = try #require(start.payload.dictionary["aps"] as? [String: Any])
        #expect(start.pushType == .liveactivity)
        #expect(aps["event"] as? String == "start")
        #expect(aps["attributes-type"] as? String == "PrintActivityAttributes")
        #expect(aps["input-push-token"] as? Int == 1) // no channel: ask for a token
        #expect((aps["content-state"] as? [String: Any])?["endsAt"] as? Double == 1000)
        #expect(aps["stale-date"] as? Int == Int(t0.timeIntervalSince1970) + 600)

        let withChannel = Pushes.activity(.start, content: content, at: t0, priority: 10, attributes: .init(jobName: "Box"), channelID: "c1")
        #expect((withChannel.payload.dictionary["aps"] as? [String: Any])?["input-push-channel"] as? String == "c1")
    }

    @Test func plannerLifecycle() throws {
        var p = ActivityPlanner()
        #expect(p.progress(try snapshot(.running), now: t0).isEmpty) // no activity yet
        let start = p.handle(event(.started), snapshot: try snapshot(.prepare, layer: 0, percent: 0), now: t0)
        guard case .start(let attrs, let content, _) = start.first else { Issue.record("no start"); return }
        #expect(attrs.jobName == "Box")
        #expect(content.phase == .preparing)

        // Progress: at most once a minute, only when something moved.
        #expect(p.progress(try snapshot(.running, layer: 1, percent: 1), now: t0 + 30) == [.update(PrintActivityAttributes.ContentState(try snapshot(.running, layer: 1, percent: 1), now: t0 + 30), priority: 10)]) // phase change
        #expect(p.progress(try snapshot(.running, layer: 2, percent: 1), now: t0 + 60).isEmpty) // < 1 min
        #expect(p.progress(try snapshot(.running, layer: 2, percent: 1), now: t0 + 95).count == 1)
        #expect(p.progress(try snapshot(.running, layer: 2, percent: 1), now: t0 + 200).isEmpty) // nothing moved

        let paused = p.handle(event(.paused, detail: "Filament ran out."), snapshot: try snapshot(.pause, layer: 2), now: t0 + 210)
        guard case .update(let pc, let priority) = paused.first else { Issue.record("no update"); return }
        #expect(pc.phase == .paused)
        #expect(pc.note == "Filament ran out.")
        #expect(priority == 10)
        #expect(p.progress(try snapshot(.pause, layer: 2), now: t0 + 400).isEmpty)
        let resumed = p.progress(try snapshot(.running, layer: 2), now: t0 + 410)
        guard case .update(let rc, 10) = resumed.first else { Issue.record("no resume"); return }
        #expect(rc.note == nil)

        let end = p.handle(event(.finished), snapshot: try snapshot(.finish, layer: 100, percent: 100), now: t0 + 5000)
        guard case .end(let ec, let dismiss) = end.first else { Issue.record("no end"); return }
        #expect(ec.phase == .finished)
        #expect(dismiss == t0 + 5000 + 1800)
        #expect(p.active == nil)
        #expect(p.handle(event(.canceled), snapshot: try snapshot(.failed), now: t0 + 6000).isEmpty)
    }

    func coordinator(_ sender: FakeSender) throws -> (PushCoordinator, DeviceStore, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = try DeviceStore(directory: dir)
        return (PushCoordinator(sender: sender, store: store, planner: ActivityPlanner(), logger: Logger(label: "test")), store, dir)
    }

    @Test func optionsFilterOnlyAlertsAndPersistAcrossRegistration() async throws {
        let sender = FakeSender()
        let (c, store, dir) = try coordinator(sender)
        defer { try? FileManager.default.removeItem(at: dir) }
        let original = Device(token: "a", environment: .sandbox, pushToStartToken: "start-a")
        try await store.register(original)
        try await store.register(Device(token: "b", environment: .sandbox))
        let muted = AlertOptions(muted: [.autoDry, .started, .firstLayer, .runoutNotice])
        #expect(try await store.notificationOptions(for: "a", updating: muted) == muted)
        try await store.register(original)
        let restored = try DeviceStore(directory: dir)
        #expect(try await restored.notificationOptions(for: "a", updating: nil) == muted)
        #expect(try await restored.notificationOptions(for: "b", updating: nil) == AlertOptions())
        await c.handle(event(.started), snapshot: try snapshot(.running, layer: 1), now: t0)
        await c.handle(event(.firstLayerDone), snapshot: nil)
        await c.dryerConfirmed("Upper")
        await c.handle(event(.hmsWarning, code: "1800_2000_0003_0001"), snapshot: nil)
        await c.handle(event(.paused, code: "runout"), snapshot: nil)
        let targets = await sender.sent.map(\.target)
        #expect(targets == ["b", "start-a", "b", "b", "b", "a", "b"])
    }

    @Test func coordinatorWithoutAChannelUsesActivityTokens() async throws {
        let sender = FakeSender()
        let (c, store, dir) = try coordinator(sender)
        defer { try? FileManager.default.removeItem(at: dir) }
        try await store.register(Device(token: "phone", environment: .sandbox, pushToStartToken: "pts"))

        await c.handle(event(.started), snapshot: try snapshot(.prepare, layer: 0, percent: 0), now: t0)
        var sent = await sender.sent
        #expect(sent.map(\.target) == ["phone", "pts"])
        #expect((sent[1].request.payload.dictionary["aps"] as? [String: Any])?["input-push-token"] as? Int == 1)

        // The app reports the activity's token; updates go to it.
        try await store.register(Device(token: "phone", environment: .sandbox, activityToken: "act"))
        await c.progress(try snapshot(.running, layer: 1), now: t0 + 70)
        sent = await sender.sent
        #expect(sent.last?.target == "act")

        // State survives a restart (a new store reading the same file).
        let reread = try DeviceStore(directory: dir)
        #expect(await reread.state.planner.active?.jobName == "Box")
        #expect(await reread.devices.first?.activityToken == "act")
    }

    @Test func coordinatorBroadcastsWithAChannel() async throws {
        let sender = FakeSender()
        await sender.setChannelWorks()
        let (c, store, dir) = try coordinator(sender)
        defer { try? FileManager.default.removeItem(at: dir) }
        try await store.register(Device(token: "phone", environment: .sandbox, pushToStartToken: "pts"))
        try await store.register(Device(token: "phone2", environment: .sandbox, pushToStartToken: "pts2"))

        await c.handle(event(.started), snapshot: try snapshot(.prepare, layer: 0, percent: 0), now: t0)
        #expect((await sender.sent.last?.request.payload.dictionary["aps"] as? [String: Any])?["input-push-channel"] as? String == "chan-sandbox-1")
        await c.handle(event(.finished), snapshot: try snapshot(.finish, layer: 100, percent: 100), now: t0 + 9000)
        let broadcasts = await sender.sent.filter { $0.kind == "broadcast" }
        #expect(broadcasts.count == 1) // once per environment, not per phone
        #expect((broadcasts[0].request.payload.dictionary["aps"] as? [String: Any])?["event"] as? String == "end")
    }

    @Test func eachPrintGetsItsOwnChannel() async throws {
        let sender = FakeSender()
        await sender.setChannelWorks()
        let (c, store, dir) = try coordinator(sender)
        defer { try? FileManager.default.removeItem(at: dir) }
        try await store.register(Device(token: "phone", environment: .sandbox, pushToStartToken: "pts"))
        await c.handle(event(.started), snapshot: try snapshot(.prepare), now: t0)
        await c.handle(event(.finished), snapshot: try snapshot(.finish), now: t0 + 100)
        await c.handle(event(.started), snapshot: try snapshot(.prepare), now: t0 + 200)
        #expect(await store.state.channels[.sandbox] == "chan-sandbox-2")
        #expect(await sender.deleted == ["chan-sandbox-1"])
    }

    @Test func aLateActivityTokenGetsTheEnd() async throws {
        let sender = FakeSender()
        let (c, store, dir) = try coordinator(sender)
        defer { try? FileManager.default.removeItem(at: dir) }
        try await store.register(Device(token: "phone", environment: .sandbox, pushToStartToken: "pts"))
        await c.handle(event(.started), snapshot: try snapshot(.prepare), now: t0)
        await c.handle(event(.finished), snapshot: try snapshot(.finish), now: t0 + 60) // before the token arrived
        let late = Device(token: "phone", environment: .sandbox, activityToken: "act")
        try await store.register(late)
        await c.registered(late, now: t0 + 90)
        let last = await sender.sent.last
        #expect(last?.target == "act")
        #expect((last?.request.payload.dictionary["aps"] as? [String: Any])?["event"] as? String == "end")
    }

    @Test func olderStateFilesStillLoad() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // As written by f33ee72.
        try Data(#"{"channels":[],"devices":[],"planner":{"progressEvery":60}}"#.utf8).write(to: dir.appendingPathComponent("state.json"))
        #expect(await (try DeviceStore(directory: dir)).state.planner.active == nil)
        try Data("{not json".utf8).write(to: dir.appendingPathComponent("state.json"))
        #expect(throws: (any Error).self) { try DeviceStore(directory: dir) } // not silently emptied
    }

    @Test func legacyEventRowsStillDecode() throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let e = try decoder.decode(PrinterEvent.self, from: Data(#"{"kind":"finished","at":"2026-12-16T10:00:00Z","jobName":"Box"}"#.utf8))
        #expect(e.id.hasPrefix("legacy-"))
        let a = try decoder.decode(PrinterEvent.self, from: Data(#"{"kind":"hmsWarning","at":"2026-12-16T10:00:00Z","code":"1"}"#.utf8))
        let b = try decoder.decode(PrinterEvent.self, from: Data(#"{"kind":"hmsWarning","at":"2026-12-16T10:00:00Z","code":"2"}"#.utf8))
        #expect(a.id != b.id)
        #expect(a.id == (try decoder.decode(PrinterEvent.self, from: Data(#"{"kind":"hmsWarning","at":"2026-12-16T10:00:00Z","code":"1"}"#.utf8))).id)
        #expect(e.taskID == nil)
    }

    @Test func deadTokensAreDropped() async throws {
        let sender = FakeSender()
        let (c, store, dir) = try coordinator(sender)
        defer { try? FileManager.default.removeItem(at: dir) }
        try await store.register(Device(token: "old", environment: .sandbox))
        try await store.register(Device(token: "phone", environment: .sandbox, pushToStartToken: "pts"))
        await sender.kill("old")
        await sender.kill("pts")
        await c.handle(event(.started), snapshot: try snapshot(.prepare), now: t0)
        let devices = await store.devices
        #expect(devices.map(\.token) == ["phone"])
        #expect(devices.first?.pushToStartToken == nil)
    }

    @Test func jwtShape() throws {
        let key = P256Key.make()
        let jwt = try APNsClient.jwt(keyID: "KEY", teamID: "TEAM", key: key, issuedAt: t0)
        let parts = jwt.split(separator: ".")
        #expect(parts.count == 3)
        #expect(!jwt.contains("="))
    }
}

import Crypto
enum P256Key { static func make() -> P256.Signing.PrivateKey { P256.Signing.PrivateKey() } }

/// A small running report: job "Box", 100 layers, 50 minutes left.
func printingFixture() throws -> JSONValue {
    ["print": ["command": "push_status", "msg": 0, "gcode_state": "RUNNING", "subtask_name": "Box.gcode.3mf",
               "layer_num": 10, "total_layer_num": 100, "mc_percent": 5, "mc_remaining_time": 50]]
}

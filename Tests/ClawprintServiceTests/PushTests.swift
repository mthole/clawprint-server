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
    var unreachable = false
    func setUnreachable(_ value: Bool) { unreachable = value }
    func kill(_ token: String) { dead.insert(token) }

    func send(_ push: APNsRequest, toDevice deviceToken: String, environment: APNsEnvironment) async throws {
        if holdStart, (push.payload.dictionary["aps"] as? [String: Any])?["event"] as? String == "start" {
            holdStart = false
            await withCheckedContinuation { pendingStart = $0 }
        }
        if dead.contains(deviceToken) { throw APNsError(status: 410, reason: "Unregistered") }
        if unreachable { throw URLError(.cannotConnectToHost) }
        sent.append(Sent(kind: "device", target: deviceToken, request: push))
    }
    func broadcast(_ push: APNsRequest, channelID: String, environment: APNsEnvironment) async throws {
        if unreachable { throw URLError(.cannotConnectToHost) }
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

    @Test func actionableAlertBindsTheOriginalInstallationAndPrinter() throws {
        let target = Pairing.digest("clawprint/action/2/office.printer")
        let push = Pushes.alert(for: event(.paused), target: target).payload.dictionary
        #expect((push["event"] as? [String: Any])?["target"] as? String == target)
        #expect((push["aps"] as? [String: Any])?["category"] as? String == "PRINT_PAUSED_TARGETED")
        let readOnly = Pushes.alert(for: event(.paused), controls: false, target: target).payload.dictionary
        #expect((readOnly["aps"] as? [String: Any])?["category"] == nil)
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

    @Test func escapedTitlesAreForDisplayOnly() throws {
        let raw = "Pilot&amp;apos;s R&amp;D"
        let event = PrinterEvent(kind: .started, at: t0, jobName: raw)
        let alert = try #require(Pushes.alert(for: event).payload.dictionary["aps"] as? [String: Any])
        #expect((alert["alert"] as? [String: String])?["subtitle"] == "Pilot's R&D")
        #expect(alert["thread-id"] as? String == "print-" + raw)
        let start = Pushes.activity(.start, content: .init(phase: .printing, percent: 1),
            at: t0, priority: 10, attributes: .init(jobName: raw), alert: ("Printing", raw))
        let frame = try #require(start.payload.dictionary["aps"] as? [String: Any])
        #expect((frame["attributes"] as? [String: String])?["jobName"] == raw)
        #expect((frame["alert"] as? [String: String])?["body"] == "Pilot's R&D")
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

    @Test func directRotationKeepsConsentAndSignOutWinsOverALateRetry() async throws {
        let (_, installed, dir) = try coordinator(FakeSender())
        defer { try? FileManager.default.removeItem(at: dir) }
        let proof = String(repeating: "a", count: 64)
        let first = DirectClaim(proof: proof, sequence: 1)
        let a = Device(token: "old", environment: .sandbox, pushToStartToken: "start", activityToken: "first-job")
        try await installed.register(a) // Before the upgrade.
        let defaults = AlertOptions(muted: [.started])
        let lab = AlertOptions(muted: [.autoDry, .firstLayer])
        _ = try await installed.notificationOptions(for: a.token, updating: defaults)
        try await installed.register(a, claim: first)
        _ = try await installed.printerPreference(.init(scope: "original", deviceToken: a.token, enabled: false), for: "A")
        _ = try await installed.printerPreference(.init(scope: "lab", deviceToken: a.token, enabled: true), for: "B")
        _ = try await installed.printerPreference(.init(scope: "lab", deviceToken: a.token, options: lab), for: "B")
        let replacement = Device(token: "new", environment: .production)
        let store = try DeviceStore(directory: dir)
        try await store.register(replacement, claim: DirectClaim(proof: proof, sequence: 3))
        await #expect(throws: RelayFailure.refused) {
            try await store.register(a, claim: DirectClaim(proof: proof, sequence: 2))
        }
        await #expect(throws: RelayFailure.refused) {
            try await store.register(replacement, claim: DirectClaim(proof: String(repeating: "b", count: 64), sequence: 4))
        }
        #expect(await store.devices.map(\.token) == ["new"])
        let phone = try #require(await store.devices.first)
        #expect(phone.listening(to: "original") == nil)
        #expect(phone.listening(to: "lab")?.alertOptions == lab)
        #expect(phone.alertOptions == defaults)
        #expect(phone.pushToStartToken == nil && phone.activityToken == nil)
        try await store.expire(token: replacement.token)
        let back = try DeviceStore(directory: dir)
        #expect(await back.devices.isEmpty)
        let fresh = Device(token: "final", environment: .production)
        try await back.register(fresh, claim: DirectClaim(proof: proof, sequence: 4))
        #expect(await back.devices.first?.listening(to: "original") == nil)
        #expect(await back.devices.first?.listening(to: "lab")?.alertOptions == lab)
        // The token could rotate again while the app signs out.
        try await back.unregister(DirectClaim(proof: proof, sequence: 5), token: "different")
        let signedOut = try DeviceStore(directory: dir)
        await #expect(throws: RelayFailure.refused) {
            try await signedOut.register(a, claim: DirectClaim(proof: proof, sequence: 6))
        }
        #expect(await signedOut.devices.isEmpty)
        let persisted = try String(contentsOf: dir.appendingPathComponent("state.json"), encoding: .utf8)
        #expect(!persisted.contains(proof) && !persisted.contains("first-job"))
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

    @Test func directRegistrationIsSharedButEveryPrinterAndFollowerOwnsItsActivity() async throws {
        let sender = FakeSender()
        await sender.setChannelWorks()
        let (_, store, root) = try coordinator(sender)
        defer { try? FileManager.default.removeItem(at: root) }
        let a = PrinterRecord(serialDigest: PrinterRecord.digest("EXAMPLEH2C00001"))
        let b = PrinterRecord(serialDigest: PrinterRecord.digest("EXAMPLEH2C00002"))
        let user = PrinterPrincipal(kind: "proxy", credential: "test-bearer", canEdit: true)
        func authorize(_ grant: PrinterRecord.Grant?) throws {
            var machine = b
            machine.grants[user.key] = grant
            let manifest = PrinterManifest(legacyPrinterID: a.id, printers: [a, machine])
            try JSONEncoder().encode(manifest).write(to: root.appendingPathComponent("printers.json"), options: .atomic)
        }
        try authorize(.init(edit: false))
        let home = DirectAudience(binding: .init(root: root, record: a, legacy: true), principal: user, phones: store)
        let peer = DirectAudience(binding: .init(root: root, record: b, legacy: false), principal: user, phones: store)
        let scope = try #require(peer.key)
        let aPush = PushCoordinator(sender: sender, store: store, planner: .init(), logger: Logger(label: "A"), direct: home)
        let folder = root.appendingPathComponent(b.id)
        let second = try DeviceStore(directory: folder)
        let bPush = PushCoordinator(sender: sender, store: second, planner: .init(), logger: Logger(label: "B"), direct: peer)
        let one = Device(token: "phone-one", environment: .sandbox, pushToStartToken: "one-start", activityToken: "old-token")
        let two = Device(token: "phone-two", environment: .sandbox, pushToStartToken: "two-start")
        try await store.register(one)
        try await store.register(two)
        var snap = try snapshot(.running)
        snap.jobName = "Box"
        snap.taskID = "42"
        var start = event(.started)
        start.taskID = snap.taskID
        await bPush.handle(start, snapshot: snap, now: t0)
        #expect(await sender.sent.isEmpty)
        #expect(try await !store.printerPreference(.init(scope: scope, deviceToken: one.token), for: b.id).enabled)
        await #expect(throws: RelayFailure.disabled) {
            _ = try await store.printerPreference(.init(scope: scope, deviceToken: "foreign", enabled: true), for: b.id)
        }
        let muted = AlertOptions(muted: [.started, .autoDry])
        _ = try await store.printerPreference(.init(scope: scope, deviceToken: one.token, enabled: true), for: b.id)
        _ = try await store.printerPreference(.init(scope: scope, deviceToken: one.token, options: muted), for: b.id)
        try await store.register(one)
        await bPush.progress(snap, now: t0.addingTimeInterval(10))
        await aPush.handle(start, snapshot: snap, now: t0)
        let id = Pairing.digest(one.token)
        let channel = try #require(await peer.channel(id, for: snap, in: second, environment: .sandbox))
        let original = try #require(await home.channel(id, for: snap, in: store, environment: .sandbox))
        #expect(channel != original)
        #expect(await peer.channel(Pairing.digest(two.token), for: snap, in: second, environment: .sandbox) == nil)
        #expect(await peer.channel(id, for: snap, in: second, environment: .production) == nil)
        let sent = await sender.sent
        #expect(sent.filter { $0.target == "one-start" }.count == 2)
        #expect(sent.filter { $0.target == "two-start" }.count == 1)
        let live = try #require(sent.first?.request.payload.dictionary["aps"] as? [String: Any])
        #expect((live["attributes"] as? [String: String])?["scope"] == scope)
        let recovered = try DeviceStore(directory: folder)
        #expect(await recovered.devices.isEmpty)
        #expect(await peer.channel(id, for: snap, in: recovered, environment: .sandbox) == channel)
        let resume = PushCoordinator(sender: sender, store: recovered, planner: await recovered.state.planner,
                                     logger: Logger(label: "restarted"), direct: peer)
        await resume.progress(snap, now: t0.addingTimeInterval(20))
        await resume.dryerConfirmed("Dryer")
        #expect(await sender.sent.count == sent.count)
        await resume.handle(event(.paused), snapshot: nil)
        let warning = try #require(await sender.sent.last)
        #expect(warning.target == one.token)
        #expect((warning.request.payload.dictionary["event"] as? [String: String])?["scope"] == scope)
        #expect((warning.request.payload.dictionary["aps"] as? [String: Any])?["category"] == nil)
        #expect(warning.request.collapseID?.count == 64)
        _ = try await store.printerPreference(.init(scope: scope, deviceToken: two.token, enabled: true), for: b.id)
        await resume.progress(snap, now: t0.addingTimeInterval(25))
        let secondChannel = try #require(await peer.channel(Pairing.digest(two.token), for: snap, in: recovered, environment: .sandbox))
        #expect(secondChannel != channel)
        _ = try await store.printerPreference(.init(scope: scope, deviceToken: one.token, enabled: false), for: b.id)
        #expect(await peer.channel(id, for: snap, in: recovered, environment: .sandbox) == nil)
        await resume.progress(snap, now: t0.addingTimeInterval(30))
        #expect(await sender.deleted == [channel])
        try authorize(nil)
        await resume.progress(snap, now: t0.addingTimeInterval(40))
        #expect(await sender.deleted == [channel, secondChannel])
        try authorize(.init(edit: true))
        #expect(peer.key != scope)
        await resume.progress(snap, now: t0.addingTimeInterval(50))
        #expect(await sender.channelsMade == 3)
        #expect(await home.channel(id, for: snap, in: store, environment: .sandbox) == original)
        await store.retirePrinter(using: sender, now: t0.addingTimeInterval(60))
        #expect(await store.devices.count == 2)
        #expect(await home.channel(id, for: snap, in: store, environment: .sandbox) == nil)
        #expect(await sender.deleted.last == original)
    }

    @Test func revokedFollowerGetsOnlyLastPermittedStateAfterOfflineCompletion() async throws {
        let sender = FakeSender()
        await sender.setChannelWorks()
        let (_, store, root) = try coordinator(sender)
        defer { try? FileManager.default.removeItem(at: root) }
        let a = PrinterRecord(serialDigest: PrinterRecord.digest("EXAMPLEH2C00001"))
        let b = PrinterRecord(serialDigest: PrinterRecord.digest("EXAMPLEH2C00002"))
        let user = PrinterPrincipal(kind: "proxy", credential: "test-bearer", canEdit: true)
        func authorize(_ grant: PrinterRecord.Grant?) throws {
            var machine = b
            machine.grants[user.key] = grant
            let manifest = PrinterManifest(legacyPrinterID: a.id, printers: [a, machine])
            try JSONEncoder().encode(manifest).write(to: root.appendingPathComponent("printers.json"), options: .atomic)
        }
        try authorize(.init(edit: false))
        let peer = DirectAudience(binding: .init(root: root, record: b, legacy: false), principal: user, phones: store)
        let scope = try #require(peer.key)
        let folder = root.appendingPathComponent(b.id)
        let second = try DeviceStore(directory: folder)
        let c = PushCoordinator(sender: sender, store: second, planner: .init(), logger: Logger(label: "B"), direct: peer)
        for id in ["current", "revoked"] {
            try await store.register(Device(token: id, environment: .sandbox, pushToStartToken: id + "-start"))
            _ = try await store.printerPreference(.init(scope: scope, deviceToken: id, enabled: true), for: b.id)
        }
        let snap = try snapshot(.running, percent: 16)
        await c.handle(event(.started), snapshot: snap, now: t0)
        let current = try #require(await peer.channel(Pairing.digest("current"), for: snap, in: second, environment: .sandbox))
        let revoked = try #require(await peer.channel(Pairing.digest("revoked"), for: snap, in: second, environment: .sandbox))
        _ = try await store.printerPreference(.init(scope: scope, deviceToken: "revoked", enabled: false), for: b.id)
        await sender.setUnreachable(true)
        await c.handle(event(.finished), snapshot: try snapshot(.finish), now: t0 + 2)
        #expect(await sender.deleted.isEmpty)
        let disk = try DeviceStore(directory: folder)
        #expect(await disk.state.retiring?.count == 2)
        #expect(await disk.devices.isEmpty)
        await sender.setUnreachable(false)
        #expect(await disk.retirePrinter(using: sender, now: t0 + 45))
        let ends = await sender.sent.filter { $0.kind == "broadcast" }
        #expect(ends.count == 2)
        for (channel, percent) in [(current, 100), (revoked, 16)] {
            let first = try #require(ends.first { $0.target == channel })
            let aps = try #require(first.request.payload.dictionary["aps"] as? [String: Any])
            #expect(aps["event"] as? String == "end")
            #expect((aps["content-state"] as? [String: Any])?["percent"] as? Int == percent)
        }
        #expect(Set(await sender.deleted) == Set([current, revoked]))
    }

    @Test func lateTokenCanRetryARefillWithoutAnotherAlert() async throws {
        let sender = FakeSender()
        let (c, store, dir) = try coordinator(sender)
        defer { try? FileManager.default.removeItem(at: dir) }
        try await store.register(Device(token: "phone", environment: .sandbox, pushToStartToken: "start"))
        var s = try snapshot(.running)
        s.jobName = "Box"
        s.taskID = "42"
        await c.handle(event(.started), snapshot: s, now: t0)
        s.gcodeState = .pause
        s.stage = .init(id: 6)
        await c.handle(event(.paused, code: "runout"), snapshot: s, now: t0 + 1)
        let late = Device(token: "phone", environment: .sandbox, activityToken: "late")
        try await store.register(late)
        await sender.setUnreachable(true)
        await c.registered(late, now: t0 + 2)
        await sender.setUnreachable(false)
        let before = await sender.sent
        await c.progress(s, now: t0 + 11)
        #expect(await sender.sent == before)
        await c.progress(s, now: t0 + 12)
        await c.progress(s, now: t0 + 33)
        let extra = await sender.sent.dropFirst(before.count)
        #expect(extra.map(\.target) == ["late"])
        let frame = try #require(extra.first?.request)
        let aps = try #require(frame.payload.dictionary["aps"] as? [String: Any])
        #expect(frame.priority == 10 && aps["event"] as? String == "update")
        #expect(aps["timestamp"] as? Int == Int(t0.timeIntervalSince1970) + 2)
        #expect((aps["content-state"] as? [String: Any])?["attention"] as? String == "runout")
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

    @Test func restartDuringRolloverNeverBroadcastsANewJobOnTheOldChannel() async throws {
        let sender = FakeSender()
        await sender.setChannelWorks()
        let (initial, store, dir) = try coordinator(sender)
        defer { try? FileManager.default.removeItem(at: dir) }
        try await store.register(Device(token: "phone", environment: .sandbox, pushToStartToken: "start"))
        var snap = try snapshot(.running, layer: 92, percent: 90)
        snap.jobName = "Box"
        snap.taskID = "42"
        var start = event(.started)
        start.taskID = "42"
        await initial.handle(start, snapshot: snap, now: t0)
        let old = try #require(await store.state.channels[.sandbox])
        var next = await store.state.planner
        snap.layer = 1
        snap.percent = 2
        _ = next.handle(start, snapshot: snap, now: t0 + 100)
        try await store.setPlanner(next, starting: true)
        let disk = try DeviceStore(directory: dir)
        #expect(await disk.state.channel(for: snap, environment: .sandbox) == nil)
        let restarted = PushCoordinator(sender: sender, store: disk, planner: await disk.state.planner, logger: Logger(label: "restart"))
        await sender.setUnreachable(true)
        await restarted.progress(snap, now: t0 + 210)
        let current = try #require(await disk.state.channel(for: snap, environment: .sandbox))
        #expect(current != old)
        #expect(await disk.state.retiring?.count == 1)
        await sender.setUnreachable(false)
        let again = try DeviceStore(directory: dir)
        let reloaded = PushCoordinator(sender: sender, store: again, planner: await again.state.planner, logger: Logger(label: "retry"))
        snap.percent = 39
        await reloaded.progress(snap, now: t0 + 330)
        let prior = await sender.sent.filter { $0.target == old }
        #expect(prior.count == 1)
        let end = try #require(prior.first?.request.payload.dictionary["aps"] as? [String: Any])
        #expect(end["event"] as? String == "end")
        #expect((end["content-state"] as? [String: Any])?["percent"] as? Int == 90)
        #expect(await sender.deleted == [old])
        #expect(await again.state.retiring?.isEmpty == true)
        #expect(await sender.sent.filter { $0.target == current }.count == 1)
    }

    @Test func originalRetirementRetriesOnlyTheRunningActivityToken() async throws {
        let sender = FakeSender()
        let (c, store, dir) = try coordinator(sender)
        defer { try? FileManager.default.removeItem(at: dir) }
        try await store.register(Device(token: "phone", environment: .sandbox, pushToStartToken: "start"))
        await c.handle(event(.started), snapshot: try snapshot(.running), now: t0)
        try await store.register(Device(token: "phone", environment: .sandbox, activityToken: "activity"))
        await sender.setUnreachable(true)
        #expect(await !store.retirePrinter(using: sender, now: t0 + 5))
        let disk = try DeviceStore(directory: dir)
        #expect(await disk.devices.first?.activityToken == nil)
        await sender.setUnreachable(false)
        #expect(await disk.retirePrinter(using: sender, now: t0 + 65))
        #expect(await disk.retirePrinter(using: sender, now: t0 + 80))
        let ends = await sender.sent.filter { $0.target == "activity" }
        #expect(ends.count == 1)
        #expect((ends.first?.request.payload.dictionary["aps"] as? [String: Any])?["event"] as? String == "end")
        #expect(await sender.deleted.isEmpty)
        #expect(await disk.devices.map(\.token) == ["phone"])
    }

    @Test(arguments: [true, false])
    func failedFinishSurvivesRestartAndRemoval(onChannel: Bool) async throws {
        let sender = FakeSender()
        if onChannel { await sender.setChannelWorks() }
        let (c, store, dir) = try coordinator(sender)
        defer { try? FileManager.default.removeItem(at: dir) }
        try await store.register(Device(token: "phone", environment: .sandbox, pushToStartToken: "start"))
        await c.handle(event(.started), snapshot: try snapshot(.running), now: t0)
        try await store.register(Device(token: "phone", environment: .sandbox, activityToken: "activity"))
        await sender.setUnreachable(true)
        await c.handle(event(.finished), snapshot: try snapshot(.finish), now: t0 + 4)
        #expect(await sender.deleted.isEmpty)
        #expect(await !store.retirePrinter(using: sender, now: t0 + 5))
        let disk = try DeviceStore(directory: dir)
        #expect(await disk.devices.first?.activityToken == nil)
        await sender.setUnreachable(false)
        #expect(await disk.retirePrinter(using: sender, now: t0 + 65))
        #expect(await disk.retirePrinter(using: sender, now: t0 + 80))
        let ends = await sender.sent.filter { $0.target == "activity" || $0.kind == "broadcast" }
        #expect(ends.count == 1)
        let first = try #require(ends.first)
        #expect(first.target == (onChannel ? "chan-sandbox-1" : "activity"))
        let aps = try #require(first.request.payload.dictionary["aps"] as? [String: Any])
        #expect(aps["event"] as? String == "end")
        #expect((aps["content-state"] as? [String: Any])?["percent"] as? Int == 100)
        #expect(aps["dismissal-date"] as? Int == Int(t0.timeIntervalSince1970) + 4 + 1800)
        #expect(await sender.deleted == (onChannel ? ["chan-sandbox-1"] : []))
        #expect(await disk.devices.map(\.token) == ["phone"])
    }

    @Test func retryOfALateTokenCannotEndTheNextPrint() async throws {
        let sender = FakeSender()
        let (c, store, dir) = try coordinator(sender)
        defer { try? FileManager.default.removeItem(at: dir) }
        try await store.register(Device(token: "phone", environment: .sandbox, pushToStartToken: "start"))
        await c.handle(event(.started), snapshot: try snapshot(.running), now: t0)
        await c.handle(event(.finished), snapshot: try snapshot(.finish), now: t0 + 10)
        let late = Device(token: "phone", environment: .sandbox, activityToken: "old")
        try await store.register(late)
        await sender.setUnreachable(true)
        await c.registered(late, now: t0 + 12)
        await sender.setUnreachable(false)
        await c.handle(event(.started), snapshot: try snapshot(.running), now: t0 + 20)
        // Rotation of the push-to-start token can repost data from the previous activity.
        try await store.register(late)
        await c.registered(late, now: t0 + 21)
        #expect(await store.devices.first?.activityToken == nil)
        try await store.register(Device(token: "phone", environment: .sandbox, activityToken: "new"))
        try await store.register(late)
        await c.registered(late, now: t0 + 22)
        await c.registered(Device(token: "phone", environment: .production, activityToken: "new"), now: t0 + 23)
        #expect(await store.devices.first?.activityToken == "new")
        let disk = try DeviceStore(directory: dir)
        #expect(await disk.flushRetirements(using: sender, now: t0 + 65))
        let after = try DeviceStore(directory: dir)
        try await after.register(late)
        #expect(await after.devices.first?.activityToken == "new")
        let sent = await sender.sent.filter { $0.target == "old" || $0.target == "new" }
        #expect(sent.map(\.target) == ["old"])
        let aps = try #require(sent.first?.request.payload.dictionary["aps"] as? [String: Any])
        #expect(aps["event"] as? String == "end")
        #expect((aps["content-state"] as? [String: Any])?["percent"] as? Int == 100)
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

import BambuKit
import Crypto
import Foundation
import Hummingbird
import HummingbirdTesting
import Testing

@testable import ClawprintService

private actor TestRelay: RelayTransport {
  var packets: [RelayEnvelope] = []
  var denied = false
  var attention = true
  func simulateLegacy() { attention = false }
  var loseResponse = false
  func lose(_ value: Bool) { loseResponse = value }
  func block() { denied = true }
  func unblock() { denied = false }
  func post(_ envelope: RelayEnvelope) throws -> RelayReceipt {
    if denied { throw RelayFailure.refused }
    packets.append(envelope)
    let event = try JSONDecoder().decode(RelayMessage.self, from: envelope.data)
    if loseResponse { throw RelayFailure.limited }
    let channel = event.scope == nil ? "test-channel" : "other-channel"
    return RelayReceipt(channel: event.activity == "start" ? channel : nil, scope: event.scope, supportsAttention: attention)
  }
}

@Suite struct NotificationRelayTests {
  let first = String(repeating: "ab", count: 32)
  let second = String(repeating: "bc", count: 32)
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

  func setup(_ token: String) throws {
    let pairing = directory.appendingPathComponent("pairing", isDirectory: true)
    try FileManager.default.createDirectory(at: pairing, withIntermediateDirectories: true)
    try Data("100 sample".utf8).write(
      to: pairing.appendingPathComponent("device-" + Pairing.digest(token)))
  }

  @Test func consentIsolationPrivacyAndRevocation() async throws {
    defer { try? FileManager.default.removeItem(at: directory) }
    let transport = TestRelay()
    try setup(first)
    try setup(second)
    let api = try NotificationRelay(directory: directory, transport: transport)
    let one = try await api.settings(first)
    let two = try await api.settings(second)
    #expect(one.route != two.route)
    #expect(!one.enabled && !two.enabled)
    await api.drying()
    #expect(await transport.packets.isEmpty)
    try await api.enable(first)
    #expect(try await api.settings(first).enabled)
    #expect(try await !api.settings(second).enabled)
    let t = Date()
    var snap = try PushTests().snapshot(.running)
    snap.jobName = "secret-file-name"
    snap.taskID = "privateTaskID"
    let started = PrinterEvent(
      kind: .started, at: t, jobName: snap.jobName, detail: "some-secret", taskID: snap.taskID)
    await api.handle(started, snapshot: snap, now: t)
    try await api.test(first)
    let sent = await transport.packets
    #expect(sent.count == 3)
    for packet in sent {
      #expect(packet.route == one.route)
      let publicKey = try Curve25519.Signing.PublicKey(
        rawRepresentation: Data(
          stride(from: 0, to: 64, by: 2).map {
            UInt8(packet.route.dropFirst($0).prefix(2), radix: 16)!
          }))
      #expect(publicKey.isValidSignature(packet.signature, for: packet.data))
      let message = String(decoding: packet.data, as: UTF8.self)
      for forbidden in [
        first, second, Pairing.digest(first), "secret", "privateTaskID", "printer", "camera",
        "gcode", "url",
      ] {
        #expect(!message.contains(forbidden))
      }
    }
    let snapshot = snap
    #expect(await api.channel(first, for: snapshot) == "test-channel")
    #expect(await api.channel(second, for: snapshot) == nil)
    let restarted = try NotificationRelay(directory: directory, transport: transport)
    #expect(try await restarted.settings(first).enabled)
    #expect(await restarted.channel(first, for: snapshot) == "test-channel")
    try await Pairing(directory: directory).revoke(first)
    await restarted.drying()
    let latest = await transport.packets
    #expect(latest.count == 4)
    if latest.count == 4 {
      #expect(try JSONDecoder().decode(RelayMessage.self, from: latest[3].data).kind == "revoke")
    }
    await #expect(throws: RelayFailure.self) { try await restarted.test(first) }
  }

  @Test(arguments: [true, false])
  func hostedAttentionUsesOnlyAdvertisedCategories(legacy: Bool) async throws {
    defer { try? FileManager.default.removeItem(at: directory) }
    try setup(first)
    let transport = TestRelay()
    if legacy { await transport.simulateLegacy() }
    let api = try NotificationRelay(directory: directory, transport: transport)
    let mute = AlertOptions(muted: [.runoutNotice, .runoutPause])
    _ = try await api.notificationOptions(for: first, updating: mute)
    try await api.enable(first)
    let t = Date()
    var snap = try PushTests().snapshot(.running)
    snap.jobName = "private filename"
    await api.handle(.init(kind: .started, at: t, jobName: snap.jobName), snapshot: snap, now: t)
    let hms = HMSEntry(attr: 0x1800_2000, code: 0x0003_0001)
    snap.hms = [hms]
    await api.handle(.init(kind: .hmsWarning, at: t + 1, detail: "private location", code: hms.id),
                     snapshot: snap, now: t + 1)
    snap.gcodeState = .pause
    await api.handle(.init(kind: .paused, at: t + 26, code: "runout"), snapshot: snap, now: t + 26)
    snap.gcodeState = .running
    snap.hms = []
    await api.progress(snap, now: t + 27)
    await api.handle(.init(kind: .offlineMidPrint, at: t + 150), snapshot: snap, now: t + 150)
    await api.progress(snap, now: t + 155)
    let packets = await transport.packets
    let messages = try packets.map { try JSONDecoder().decode(RelayMessage.self, from: $0.data) }
    let updates = messages.filter { $0.activity == "update" }
    #expect(updates.count == 5)
    #expect(updates.allSatisfy { $0.kind == "progress" && $0.eventID == nil })
    #expect(updates.compactMap(\.attention) == (legacy ? [] : [.purging, .runout, .offline]))
    #expect(updates.last?.end != nil)
    #expect(messages.filter { $0.kind == "offlineMidPrint" }.count == 1)
    for packet in packets {
      let text = String(decoding: packet.data, as: UTF8.self)
      for forbidden in ["private", hms.id, "AMS HT", "note", "detail"] {
        #expect(!text.contains(forbidden))
      }
    }
  }

  @Test func hostedChoicesArePerPhoneAndPreserveActivityOnlyPackets() async throws {
    defer { try? FileManager.default.removeItem(at: directory) }
    try setup(first)
    try setup(second)
    let transport = TestRelay()
    let api = try NotificationRelay(directory: directory, transport: transport)
    let mute = AlertOptions(muted: [.started, .firstLayer, .autoDry, .finished, .runoutNotice])
    #expect(try await api.notificationOptions(for: first, updating: mute) == mute)
    #expect(await transport.packets.isEmpty)
    try await api.enable(first)
    try await api.disable(first)
    try await api.enable(first)
    try await api.enable(second)
    let a = try await api.settings(first).route
    let b = try await api.settings(second).route
    let restored = try NotificationRelay(directory: directory, transport: transport)
    #expect(try await restored.notificationOptions(for: first, updating: nil) == mute)
    #expect(try await restored.notificationOptions(for: second, updating: nil) == AlertOptions())
    let t = Date()
    var snap = try PushTests().snapshot(.running)
    await restored.handle(.init(kind: .started, at: t, jobName: snap.jobName), snapshot: snap, now: t)
    #expect(await restored.channel(first, for: snap) == "test-channel")
    await restored.handle(.init(kind: .firstLayerDone, at: t, jobName: snap.jobName), snapshot: nil)
    await restored.drying()
    await restored.handle(.init(kind: .hmsWarning, at: t, jobName: snap.jobName,
                                code: "1800_2000_0003_0001"), snapshot: nil)
    await restored.handle(.init(kind: .paused, at: t, jobName: snap.jobName, code: "runout"), snapshot: nil)
    snap.gcodeState = .finish
    await restored.handle(.init(kind: .finished, at: t, jobName: snap.jobName), snapshot: snap, now: t + 75)
    let sent = await transport.packets
    func messages(_ id: String) throws -> [RelayMessage] {
      try sent.filter { $0.route == id }.map { try JSONDecoder().decode(RelayMessage.self, from: $0.data) }
        .filter { !["verify", "revoke"].contains($0.kind) }
    }
    let one = try messages(a), two = try messages(b)
    #expect(one.map(\.kind) == ["progress", "filamentRunout", "progress"])
    #expect(one.compactMap(\.activity) == ["start", "end"])
    #expect(one.filter { $0.kind == "progress" }.allSatisfy { $0.eventID == nil })
    #expect(two.map(\.kind) == ["started", "firstLayerDone", "drying", "hmsWarning", "filamentRunout", "finished"])
    #expect(one.compactMap(\.run) == two.compactMap(\.run))
    try await Pairing(directory: directory).revoke(first)
    await #expect(throws: RelayFailure.disabled) {
      _ = try await restored.notificationOptions(for: first, updating: nil)
    }
    await restored.drying()
    try setup(first)
    #expect(try await restored.notificationOptions(for: first, updating: nil) == AlertOptions())
  }

  @Test func followIsPerGrantAndPerPhoneWhileTheRouteStaysShared() async throws {
    defer { try? FileManager.default.removeItem(at: directory) }
    try setup(first)
    try setup(second)
    let transport = TestRelay()
    let home = try NotificationRelay(directory: directory, transport: transport)
    let extra = directory.appendingPathComponent("extra")
    try FileManager.default.createDirectory(at: extra, withIntermediateDirectories: true)
    let a = PrinterRecord(serialDigest: PrinterRecord.digest("EXAMPLEH2C00001"))
    let b = PrinterRecord(serialDigest: PrinterRecord.digest("EXAMPLEH2C00002"))
    let principal = PrinterPrincipal(kind: "device", credential: first, canEdit: true).key
    func write(_ grant: PrinterRecord.Grant?) throws {
      var machine = b
      machine.grants[principal] = grant
      let manifest = PrinterManifest(legacyPrinterID: a.id, printers: [a, machine])
      try JSONEncoder().encode(manifest).write(to: directory.appendingPathComponent("printers.json"), options: .atomic)
    }
    try write(.init(edit: false))
    let binding = PrinterScope(root: directory, record: b, legacy: false)
    let other = try NotificationRelay(directory: extra, transport: transport, installation: directory,
                                      binding: binding, enrollment: home)
    let scope = try #require(binding.notificationScope(principal: principal))
    try await home.enable(first)
    try await home.enable(second)
    let defaults = AlertOptions(muted: [.firstLayer])
    _ = try await home.notificationOptions(for: first, updating: defaults)
    let off = try await other.preference(for: first, input: .init(scope: scope))
    #expect(off.registered && !off.enabled && off.inherited && off.options == defaults)
    await #expect(throws: RelayFailure.disabled) {
      _ = try await other.preference(for: second, input: .init(scope: scope, enabled: true))
    }
    let on = try await other.preference(for: first, input: .init(scope: scope, enabled: true))
    #expect(on.enabled && on.options == defaults)
    let custom = AlertOptions(muted: [.firstLayer, .failed])
    let changedHome = try await home.preference(for: first, input: .init(scope: "original", options: custom))
    #expect(changedHome.options == custom && !changedHome.inherited)
    #expect(try await other.preference(for: first, input: .init(scope: scope)).options == defaults)
    #expect(try await home.notificationOptions(for: first, updating: nil) == defaults)
    let quiet = AlertOptions(muted: [.started, .autoDry])
    let changed = try await other.preference(for: first, input: .init(scope: scope, options: quiet))
    #expect(!changed.inherited && changed.options == quiet)
    let t = Date()
    var fixture = try PushTests().snapshot(.running)
    fixture.jobName = "local-only"
    let snap = fixture
    let event = PrinterEvent(kind: .started, at: t, jobName: snap.jobName, taskID: snap.taskID)
    async let jobA: Void = home.handle(event, snapshot: snap, now: t)
    async let jobB: Void = other.handle(event, snapshot: snap, now: t)
    _ = await (jobA, jobB)
    #expect(await home.channel(first, for: snap) == "test-channel")
    #expect(await other.channel(first, for: snap) == "other-channel")
    #expect(await other.channel(second, for: snap) == nil)
    let packets = await transport.packets
    let route = try await home.settings(first).route
    let delivered = try packets.filter { $0.route == route }.map {
      try JSONDecoder().decode(RelayMessage.self, from: $0.data)
    }.filter { $0.activity == "start" }
    #expect(delivered.count == 2)
    #expect(delivered.first { $0.scope == nil }?.kind == "started")
    #expect(delivered.first { $0.scope == scope }?.kind == "progress")
    #expect(delivered[0].run != delivered[1].run)
    let run = await other.activity(first, for: snap)?.run
    #expect(run != nil && run == delivered.first(where: { $0.scope == scope })?.run?.uuidString)
    for packet in packets {
      let text = String(decoding: packet.data, as: UTF8.self)
      #expect(!text.contains(b.id) && !text.contains(principal) && !text.contains("local-only"))
    }
    let restarted = try NotificationRelay(directory: extra, transport: transport, installation: directory,
                                          binding: binding, enrollment: home)
    #expect(await restarted.channel(first, for: snap) == "other-channel")
    let offHome = try await home.preference(for: first, input: .init(scope: "original", enabled: false))
    #expect(!offHome.enabled && offHome.registered)
    // A device token rejected by APNs is not a withdrawal of the phone's choices.
    await transport.block()
    await #expect(throws: RelayFailure.refused) { try await home.test(first) }
    #expect(await home.needsRenewal(first))
    await restarted.drying()
    #expect(await restarted.channel(first, for: snap) == nil)
    await transport.unblock()
    try await home.enable(first)
    #expect(await !home.needsRenewal(first))
    let refreshed = try await restarted.preference(for: first, input: .init(scope: scope, enabled: true))
    #expect(refreshed.enabled && refreshed.options == quiet && !refreshed.inherited)
    #expect(try await !home.preference(for: first, input: .init(scope: "original")).enabled)
    #expect(await home.channel(first, for: snap) == nil)
    #expect(await restarted.channel(first, for: snap) == "other-channel")
    let back = try await home.preference(for: first, input: .init(scope: "original", enabled: true))
    #expect(back.enabled && back.options == custom)
    let reset = try await home.preference(for: first, input: .init(scope: "original", inherit: true))
    #expect(reset.inherited && reset.options == defaults)
    #expect(await home.channel(first, for: snap) == nil)
    await home.progress(snap, now: t.addingTimeInterval(15))
    #expect(await home.channel(first, for: snap) == "test-channel")
    let restored = try await restarted.preference(for: first, input: .init(scope: scope, inherit: true))
    #expect(restored.inherited && restored.options == defaults)
    await home.retirePrinter()
    #expect(await home.channel(first, for: snap) == nil)
    #expect(try await home.settings(first).enabled)
    #expect(await restarted.channel(first, for: snap) == "other-channel")
    #expect(try JSONDecoder().decode(RelayMessage.self, from: await transport.packets.last!.data).kind == "retire")
    await home.progress(snap, now: t.addingTimeInterval(20))
    try write(nil)
    #expect(await restarted.channel(first, for: snap) == nil)
    await restarted.retirePrinter()
    let retired = try #require(await transport.packets.last)
    #expect(try JSONDecoder().decode(RelayMessage.self, from: retired.data).kind == "unfollow")
    #expect(await home.channel(first, for: snap) == "test-channel")
    try write(.init(edit: true))
    let fresh = try #require(binding.notificationScope(principal: principal))
    #expect(scope != fresh)
    #expect(try await !restarted.preference(for: first, input: .init(scope: fresh)).enabled)
    await #expect(throws: RelayFailure.disabled) {
      _ = try await restarted.preference(for: first, input: .init(scope: scope, enabled: true))
    }
    try await home.disable(first)
    await #expect(throws: RelayFailure.disabled) {
      _ = try await restarted.preference(for: first, input: .init(scope: fresh, enabled: true))
    }
  }

  @Test func failuresNeverEnableAnUnregisteredPhone() async throws {
    defer { try? FileManager.default.removeItem(at: directory) }
    try setup(first)
    let t = TestRelay()
    await t.block()
    let api = try NotificationRelay(directory: directory, transport: t)
    await #expect(throws: RelayFailure.self) { try await api.enable(first) }
    #expect(try await !api.settings(first).enabled)
  }

  @Test func edgeErrorsAreTemporary() throws {
    for (code, type, body) in [
      (403, "text/html", "Access denied"),
      (403, "application/json", "{\"unavailable\":true}"),
      (503, "application/json", "{}"),
      (403, "text/plain; charset=UTF-8", "Forbidden"),
    ] {
      #expect(throws: RelayFailure.unavailable) {
        try HostedRelay.receipt(code: code, type: type, data: Data(body.utf8))
      }
    }
    #expect(throws: RelayFailure.refused) {
      try HostedRelay.receipt(
        code: 410, type: "application/json; charset=utf-8", data: Data("{}".utf8))
    }
  }

  @Test func inactiveOriginalRetriesAnUnacknowledgedStartAndRetirementAfterRestart() async throws {
    defer { try? FileManager.default.removeItem(at: directory) }
    try setup(first)
    let transport = TestRelay()
    let relay = try NotificationRelay(directory: directory, transport: transport)
    try await relay.enable(first)
    let snap = try PushTests().snapshot(.running)
    await transport.lose(true)
    await relay.progress(snap)
    #expect(await relay.channel(first, for: snap) == nil)
    let start = try JSONDecoder().decode(RelayMessage.self, from: await transport.packets.last!.data)
    #expect(start.run != nil && start.activity == "start")
    let offline = try NotificationRelay(directory: directory, transport: transport)
    #expect(await !offline.retirePrinter())
    let firstAttempt = try JSONDecoder().decode(RelayMessage.self, from: await transport.packets.last!.data)
    #expect(firstAttempt.kind == "retire" && firstAttempt.run == start.run)
    await transport.lose(false)
    let restored = try NotificationRelay(directory: directory, transport: transport)
    #expect(await restored.retirePrinter())
    let accepted = try JSONDecoder().decode(RelayMessage.self, from: await transport.packets.last!.data)
    #expect(accepted.id == firstAttempt.id && accepted.run == start.run)
    #expect(try await restored.settings(first).enabled)
    let count = await transport.packets.count
    #expect(await restored.retirePrinter())
    #expect(await transport.packets.count == count)
  }

  @Test func failedCompletionRetiresAfterDisableAndRestartWithoutResendingAlert() async throws {
    defer { try? FileManager.default.removeItem(at: directory) }
    try setup(first)
    let transport = TestRelay()
    let relay = try NotificationRelay(directory: directory, transport: transport)
    try await relay.enable(first)
    await relay.progress(try PushTests().snapshot(.running))
    await transport.lose(true)
    let event = PrinterEvent(kind: .finished, at: .now, jobName: "Example")
    await relay.handle(event, snapshot: try PushTests().snapshot(.finish))
    let final = try JSONDecoder().decode(RelayMessage.self, from: await transport.packets.last!.data)
    #expect(final.activity == "end" && final.run != nil)
    let disk = try NotificationRelay(directory: directory, transport: transport)
    #expect(await !disk.retirePrinter())
    await transport.lose(false)
    let restarted = try NotificationRelay(directory: directory, transport: transport)
    #expect(await restarted.retirePrinter())
    let packets = try await transport.packets.map { try JSONDecoder().decode(RelayMessage.self, from: $0.data) }
    #expect(packets.last?.kind == "retire")
    #expect(packets.last?.run == final.run)
    #expect(packets.filter { $0.kind == "finished" }.count == 1)
  }

  @Test func optInMidPrintAndNewJobAfterOptOut() async throws {
    defer { try? FileManager.default.removeItem(at: directory) }
    try setup(first)
    let transport = TestRelay()
    let relay = try NotificationRelay(directory: directory, transport: transport)
    var snap = try PushTests().snapshot(.running)
    snap.taskID = "one"
    try await relay.enable(first)
    await relay.progress(snap)
    #expect(await relay.channel(first, for: snap) == "test-channel")
    try await relay.disable(first)
    #expect(await relay.channel(first, for: snap) == nil)
    snap.taskID = "two"
    try await relay.enable(first)
    await relay.progress(snap)
    #expect(await relay.channel(first, for: snap) == "test-channel")
    let packets = await transport.packets
    let messages = try packets.map { try JSONDecoder().decode(RelayMessage.self, from: $0.data) }
    let starts = messages.filter { $0.activity == "start" }
    #expect(starts.count == 2)
    #expect(starts.first?.run != starts.last?.run)
    #expect(starts.allSatisfy { $0.kind == "progress" })
  }

  @Test func printerRoutesEnforceGrantAndScopeForEveryPhone() async throws {
    defer { try? FileManager.default.removeItem(at: directory) }
    try setup(first)
    try setup(second)
    let a = PrinterRecord(serialDigest: PrinterRecord.digest("EXAMPLEH2C00001"))
    var b = PrinterRecord(serialDigest: PrinterRecord.digest("EXAMPLEH2C00002"))
    let clientID = PrinterPrincipal(kind: "device", credential: first, canEdit: true).key
    b.grants[clientID] = .init(edit: false)
    let catalog = directory.appendingPathComponent("printers.json")
    let manifest = PrinterManifest(legacyPrinterID: a.id, printers: [a, b])
    try JSONEncoder().encode(manifest).write(to: catalog, options: .atomic)
    let transport = TestRelay()
    let home = try NotificationRelay(directory: directory, transport: transport)
    let binding = PrinterScope(root: directory, record: b, legacy: false)
    let scope = try #require(binding.notificationScope(principal: clientID))
    let child = directory.appendingPathComponent(b.id)
    try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
    let other = try NotificationRelay(directory: child, transport: transport, installation: directory,
                                      binding: binding, enrollment: home)
    let pairing = try Pairing(directory: directory)
    let viewers = try Viewers(directory: directory)
    func endpoint(_ folder: URL, _ relay: NotificationRelay, _ scope: PrinterScope) throws -> HTTPAPI {
      var api = HTTPAPI(apiToken: "", monitor: Monitor(), store: try DeviceStore(directory: folder), camera: nil,
                        eventLog: try EventLog(directory: folder)) { _ in Issue.record("unexpected hardware command") }
      api.pairing = pairing
      api.viewers = viewers
      api.relay = relay
      api.pushesEnabled = false
      api.scope = scope
      return api
    }
    let original = try endpoint(directory, home, .init(root: directory, record: a, legacy: true))
    let additional = try endpoint(child, other, binding)
    let auth: HTTPFields = [.authorization: "Bearer \(first)"]
    let otherPhone: HTTPFields = [.authorization: "Bearer \(second)"]
    let extra = "/v2/printers/\(b.id)/notifications"
    let primary = "/v2/printers/\(a.id)/notifications"
    let bID = b.id
    let grant = try JSONEncoder().encode(PrinterNotificationRequest(scope: scope, enabled: true))
    let withdraw = try JSONEncoder().encode(PrinterNotificationRequest(scope: scope, enabled: false))
    let off = try JSONEncoder().encode(PrinterNotificationRequest(scope: "original", enabled: false))
    let mute = try JSONEncoder().encode(PrinterNotificationRequest(scope: scope, options: .init(muted: [.firstLayer])))
    try await Application(router: original.router(companions: [additional])).test(.router) { client in
      try await client.execute(uri: extra, method: .post, body: .init(bytes: grant)) {
        #expect($0.status == .unauthorized)
      }
      try await client.execute(uri: extra, method: .post, headers: otherPhone, body: .init(bytes: grant)) {
        #expect($0.status == .notFound)
      }
      try await client.execute(uri: extra, method: .post, headers: auth, body: .init(bytes: off)) {
        #expect($0.status == .notFound)
      }
      try await client.execute(uri: primary, method: .post, headers: auth, body: .init(bytes: grant)) {
        #expect($0.status == .notFound)
      }
      try await client.execute(uri: extra, method: .post, headers: auth, body: .init(bytes: grant)) {
        #expect($0.status == .conflict)
      }
      try await home.enable(first)
      try await client.execute(uri: primary, method: .post, headers: auth, body: .init(bytes: off)) {
        #expect($0.status == .ok)
      }
      try await client.execute(uri: extra, method: .post, headers: auth, body: .init(bytes: grant)) {
        #expect($0.status == .ok)
        #expect($0.headers[.init("X-Clawprint-Printer")!] == bID)
        #expect($0.headers[.cacheControl] == "no-store")
        let saved = try JSONDecoder().decode(PrinterNotificationState.self, from: Data($0.body.readableBytesView))
        #expect(saved.enabled && saved.registered && saved.inherited && saved.scope == scope)
      }
      try await client.execute(uri: extra, method: .post, headers: auth, body: .init(bytes: mute)) {
        let saved = try JSONDecoder().decode(PrinterNotificationState.self, from: Data($0.body.readableBytesView))
        #expect(saved.options.muted == [.firstLayer] && !saved.inherited)
      }
      try await client.execute(uri: extra, method: .post, headers: auth, body: .init(bytes: withdraw)) {
        let saved = try JSONDecoder().decode(PrinterNotificationState.self, from: Data($0.body.readableBytesView))
        #expect(!saved.enabled)
      }
      let config = try await home.preference(for: first, input: .init(scope: "original"))
      #expect(config.registered && !config.enabled && config.options.muted.isEmpty)
      var changed = manifest
      changed.printers[1].grants = [:]
      try JSONEncoder().encode(changed).write(to: catalog, options: .atomic)
      try await client.execute(uri: extra, method: .post, headers: auth, body: .init(bytes: grant)) {
        #expect($0.status == .notFound)
      }
    }
  }

  @Test func directRegistrationHTTPUnderstandsBothPhoneFormats() async throws {
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try DeviceStore(directory: directory)
    let api = HTTPAPI(apiToken: first, monitor: Monitor(), store: store, camera: nil,
                      eventLog: try EventLog(directory: directory)) { _ in Issue.record("unexpected hardware command") }
    let auth: HTTPFields = [.authorization: "Bearer \(first)"]
    let base = #"{"environment":"sandbox","token":"\#(second)"}"#
    let active = #"{"environment":"sandbox","token":"\#(second)","claim":{"proof":"\#(first)","sequence":1}}"#
    let leave = #"{"token":"\#(second)","claim":{"proof":"\#(first)","sequence":2}}"#
    try await Application(router: api.router()).test(.router) { client in
      for data in [base, active] {
        try await client.execute(uri: "/v1/devices", method: .post, headers: auth, body: .init(string: data)) {
          #expect($0.status == .ok)
        }
      }
      #expect(await store.devices.count == 1)
      #expect(await store.devices.first?.sequence == 1)
      try await client.execute(uri: "/v1/devices/unregister", method: .post, headers: auth, body: .init(string: leave)) {
        #expect($0.status == .noContent)
      }
      try await client.execute(uri: "/v1/devices", method: .post, headers: auth, body: .init(string: active)) {
        #expect($0.status == .conflict)
      }
      #expect(await store.devices.isEmpty)
    }
  }

  @Test func noPushUntilExplicitConsent() async throws {
    defer { try? FileManager.default.removeItem(at: directory) }
    try setup(first)
    let transport = TestRelay()
    let relay = try NotificationRelay(directory: directory, transport: transport)
    var api = HTTPAPI(
      apiToken: "", monitor: Monitor(), store: try DeviceStore(directory: directory), camera: nil,
      eventLog: try EventLog(directory: directory)
    ) { _ in }
    api.pairing = try Pairing(directory: directory)
    api.relay = relay
    api.pushesEnabled = false
    let auth: HTTPFields = [.authorization: "Bearer \(first)"]
    try await Application(router: api.router()).test(.router) { client in
      try await client.execute(uri: "/v1/relay", method: .get) {
        #expect($0.status == .unauthorized)
      }
      try await client.execute(uri: "/v1/state", method: .get, headers: auth) { response in
        let s = try ClawprintAPI.decoder.decode(
          ClawprintAPI.Status.self, from: Data(response.body.readableBytesView))
        #expect(s.serverFeatures?.contains("notificationRelay:clawprint-push.crashprone.com") == true)
        #expect(s.serverFeatures?.contains("notificationRelay") == false)
        #expect(s.serverFeatures?.contains("push") == false)
        #expect(s.supportsAlertOptions == true)
        #expect(s.firstLayerChecked == false)
      }
      try await client.execute(uri: "/v1/relay", method: .get, headers: auth) {
        #expect($0.status == .ok)
      }
      #expect(await transport.packets.isEmpty)
      let path = "/v1/notification-options"
      try await client.execute(uri: path, method: .post, body: .init(string: "{}")) {
        #expect($0.status == .unauthorized)
      }
      let forged = try JSONEncoder().encode(ClawprintAPI.AlertRequest(deviceToken: second))
      try await client.execute(uri: path, method: .post, headers: auth, body: .init(bytes: forged)) {
        #expect($0.status == .badRequest)
      }
      for body in [#"{"options":{"muted":["resumed"]}}"#, "{}"] {
        try await client.execute(uri: path, method: .post, headers: auth, body: .init(string: body)) {
          #expect($0.status == .ok)
          let reply = try JSONDecoder().decode(AlertOptions.self, from: Data($0.body.readableBytesView))
          #expect(reply.muted == [.resumed])
        }
      }
      #expect(await transport.packets.isEmpty)
      #expect(try await !relay.settings(first).enabled)
      try await client.execute(uri: "/v1/relay/enable", method: .post, headers: auth) {
        #expect($0.status == .ok)
      }
      try await client.execute(uri: "/v1/relay/test", method: .post, headers: auth) {
        #expect($0.status == .ok)
      }
      try await client.execute(uri: "/v1/relay/disable", method: .post, headers: auth) {
        #expect($0.status == .ok)
      }
      #expect(try await !relay.settings(first).enabled)
      try await client.execute(uri: "/v1/pairing", method: .delete, headers: auth) {
        #expect($0.status == .noContent)
      }
      try await client.execute(uri: "/v1/relay", method: .get, headers: auth) {
        #expect($0.status == .unauthorized)
      }
    }
  }
}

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
  func block() { denied = true }
  func post(_ envelope: RelayEnvelope) throws -> RelayReceipt {
    if denied { throw RelayFailure.refused }
    packets.append(envelope)
    let event = try JSONDecoder().decode(RelayMessage.self, from: envelope.data)
    return RelayReceipt(channel: event.activity == "start" ? "test-channel" : nil)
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
      }
      try await client.execute(uri: "/v1/relay", method: .get, headers: auth) {
        #expect($0.status == .ok)
      }
      #expect(await transport.packets.isEmpty)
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

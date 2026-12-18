import AsyncHTTPClient
import BambuKit
import Crypto
import Foundation
import Logging
import NIOCore

enum RelayFailure: Error, Equatable { case unavailable, refused, limited, disabled }

struct RelayReceipt: Codable, Sendable {
  var channel: String?
}

struct RelayEnvelope: Codable, Sendable {
  let route: String
  let data: Data
  let signature: Data
}

/// A deliberately small allowlist. Never serialize a printer report, an event's
/// free-form text, a filename, a camera link, a command, or any LAN credential.
struct RelayMessage: Codable, Sendable {
  var kind: String
  var id = UUID()
  var at = Int(Date.now.timeIntervalSince1970)
  var eventID: UUID?
  var activity: String?
  var run: UUID?
  var phase: String?
  var percent: Int?
  var layer: Int?
  var total: Int?
  var end: Int?

  mutating func attach(
    _ action: String, _ progress: PrintActivityAttributes.ContentState, run: UUID
  ) {
    activity = action
    self.run = run
    phase = progress.phase.rawValue
    percent = min(max(progress.percent, 0), 100)
    layer = progress.layer.flatMap { (0...1_000_000).contains($0) ? $0 : nil }
    total = progress.totalLayers.flatMap { (0...1_000_000).contains($0) ? $0 : nil }
    if let eta = progress.endsAt, (0...2_590_000).contains(eta.timeIntervalSinceNow) {
      end = Int(eta.timeIntervalSince1970)
    }
  }
}

protocol RelayTransport: Sendable {
  func post(_ envelope: RelayEnvelope) async throws -> RelayReceipt
}

struct HostedRelay: RelayTransport {
  // The app matches this feature against its own fixed origin. A server on a
  // different relay still supports local pairing without offering broken pushes.
  static let host = "clawprint-push.crashprone.com"
  static let feature = "notificationRelay:" + host

  private static let client = HTTPClient(
    eventLoopGroupProvider: .singleton,
    configuration: .init(
      redirectConfiguration: .disallow, timeout: .init(connect: .seconds(4), read: .seconds(14))))

  func post(_ envelope: RelayEnvelope) async throws -> RelayReceipt {
    var request = HTTPClientRequest(url: "https://" + Self.host + "/v1/send")
    request.method = .POST
    request.headers.add(name: "content-type", value: "application/json")
    request.headers.add(name: "user-agent", value: "Clawprint-Server/0.2")
    request.body = .bytes(ByteBuffer(bytes: try JSONEncoder().encode(envelope)))
    let response = try await Self.client.execute(request, timeout: .seconds(18))
    let buffer = try await response.body.collect(upTo: 2048)
    return try Self.receipt(
      code: Int(response.status.code), type: response.headers.first(name: "content-type"),
      data: Data(buffer.readableBytesView))
  }

  static func receipt(code: Int, type: String?, data: Data) throws -> RelayReceipt {
    if code == 429 { throw RelayFailure.limited }
    // A firewall or proxy can itself send a 403. Never discard a subscription
    // because of an intermediary's block page or a temporary failure.
    guard type?.split(separator: ";").first?.lowercased() == "application/json" else {
      throw RelayFailure.unavailable
    }
    if code == 403 || code == 410 {
      guard data == Data("{}".utf8) else { throw RelayFailure.unavailable }
      throw RelayFailure.refused
    }
    guard code == 200 else { throw RelayFailure.unavailable }
    return try JSONDecoder().decode(RelayReceipt.self, from: data)
  }
}

/// A separate, opt-in sender for installations without their own APNs credentials.
/// The phone enrolls directly with Apple App Attest. The Docker server never needs
/// a device token and can send only for a key that phone has specifically enrolled.
public actor NotificationRelay {
  struct Settings: Codable, Sendable {
    let route: String
    let enabled: Bool
  }

  private struct Subscription: Codable {
    var channel: String?
    var joined: UUID?
  }

  private struct State: Codable {
    var subscriptions: [String: Subscription] = [:]
    // Local to a pairing, independent of consent and the current activity channel.
    var options: [String: AlertOptions]?
    var planner = ActivityPlanner()
    var run: UUID?
    var began: Date?
  }

  private let directory: URL
  private let file: URL
  private let transport: any RelayTransport
  private var state: State
  private let logger = Logger(label: "notifications")
  private var reconciled = false

  public enum Input: Sendable {
    case event(PrinterEvent, PrinterSnapshot?)
    case drying
    case tick(PrinterSnapshot?)
  }
  private let (inputs, queue) = AsyncStream.makeStream(
    of: Input.self, bufferingPolicy: .bufferingNewest(120))

  /// Keep WAN latency out of the printer, local API, and drying observation loops.
  public nonisolated func submit(_ input: Input) { queue.yield(input) }

  public func run() async {
    for await input in inputs {
      switch input {
      case .event(let event, let snapshot): await handle(event, snapshot: snapshot)
      case .drying: await drying()
      case .tick(let snapshot):
        await prune()
        if let snapshot { await progress(snapshot) }
      }
    }
  }

  static func validateSavedState(in directory: URL) throws {
    let file = directory.appendingPathComponent("relay-state.json")
    if FileManager.default.fileExists(atPath: file.path) {
      _ = try JSONDecoder().decode(State.self, from: Data(contentsOf: file))
    }
  }

  public init(directory: URL, installation: URL? = nil) throws {
    try self.init(directory: directory, transport: HostedRelay(), installation: installation)
  }

  init(directory: URL, transport: any RelayTransport, installation: URL? = nil) throws {
    self.directory = (installation ?? directory).appendingPathComponent("pairing")
    self.file = directory.appendingPathComponent("relay-state.json")
    self.transport = transport
    if FileManager.default.fileExists(atPath: file.path) {
      self.state = try JSONDecoder().decode(State.self, from: Data(contentsOf: file))
    } else {
      self.state = State()
    }
  }

  private func persist() throws {
    try JSONEncoder().encode(state).write(to: file, options: .atomic)
  }

  private func save() {
    do { try persist() } catch { logger.warning("Could not save notification state.") }
  }

  private func paired(_ device: String) -> Bool {
    Pairing.valid(device)
      && FileManager.default.fileExists(
        atPath: directory.appendingPathComponent("device-" + device).path)
  }

  // A domain-separated, deterministic key per 256-bit pairing. No new global
  // key or database of LAN bearer tokens. Rotating a pairing rotates its key.
  private func signer(_ device: String) throws -> Curve25519.Signing.PrivateKey {
    guard Pairing.valid(device) else { throw RelayFailure.disabled }
    let seed = SHA256.hash(data: Data(("clawprint/notifications/v1/" + device).utf8))
    return try .init(rawRepresentation: Data(seed))
  }

  private func route(_ device: String) throws -> String {
    try signer(device).publicKey.rawRepresentation.map { String(format: "%02x", $0) }.joined()
  }

  func settings(_ token: String) throws -> Settings {
    let device = Pairing.digest(token)
    guard paired(device) else { throw RelayFailure.disabled }
    return Settings(route: try route(device), enabled: state.subscriptions[device] != nil)
  }

  func notificationOptions(for token: String, updating options: AlertOptions?) throws -> AlertOptions {
    let device = Pairing.digest(token)
    guard paired(device) else { throw RelayFailure.disabled }
    guard let options else { return state.options?[device] ?? AlertOptions() }
    let previous = state.options
    var next = previous ?? [:]
    next[device] = options
    state.options = next
    do { try persist() } catch {
      state.options = previous
      throw error
    }
    return options
  }

  func enable(_ token: String) async throws {
    let device = Pairing.digest(token)
    guard paired(device) else { throw RelayFailure.disabled }
    _ = try await send(.init(kind: "verify"), to: device)
    guard paired(device) else { throw RelayFailure.disabled }
    if state.subscriptions.isEmpty {
      // A different job might have started while every phone was opted out.
      state = State(options: state.options)
      reconciled = false
    }
    let previous = state.subscriptions[device]
    if previous?.channel == nil { state.subscriptions[device] = Subscription() }
    do { try persist() } catch {
      state.subscriptions[device] = previous
      throw error
    }
  }

  func disable(_ token: String) async throws {
    let device = Pairing.digest(token)
    let subscribed = state.subscriptions.removeValue(forKey: device) != nil
    if !paired(device) { state.options?[device] = nil }
    try persist()
    guard subscribed else { return }
    _ = try? await send(.init(kind: "revoke"), to: device)
  }

  func test(_ token: String) async throws {
    _ = try await send(.init(kind: "test"), to: Pairing.digest(token))
  }

  func channel(_ token: String, for printer: PrinterSnapshot) -> String? {
    let device = Pairing.digest(token)
    guard printer.isPrinting, let active = state.planner.active, paired(device),
      let value = state.subscriptions[device], value.joined == state.run
    else { return nil }
    if let expected = state.planner.activeTaskID, let now = printer.taskID {
      guard expected == now else { return nil }
    } else if active.jobName != printer.jobName {
      return nil
    }
    return value.channel
  }

  private func prune() async {
    // Operator revocation and TLS rotation remove files out-of-process.
    let stale = state.subscriptions.keys.filter { !paired($0) }
    let orphaned = state.options?.keys.filter { !paired($0) } ?? []
    guard !stale.isEmpty || !orphaned.isEmpty else { return }
    for id in orphaned { state.options?[id] = nil }
    for id in stale { state.subscriptions.removeValue(forKey: id) }
    save()
    for id in stale { _ = try? await send(.init(kind: "revoke"), to: id) }
  }

  private func send(_ message: RelayMessage, to device: String) async throws -> RelayReceipt {
    let data = try JSONEncoder().encode(message)
    let packet = RelayEnvelope(
      route: try route(device), data: data, signature: try signer(device).signature(for: data))
    let attempts = ["test", "verify", "revoke"].contains(message.kind) ? 1 : 3
    for attempt in 1...attempts {
      try Task.checkCancellation()
      if message.kind != "revoke" {
        guard paired(device), message.kind == "verify" || state.subscriptions[device] != nil else {
          throw RelayFailure.disabled
        }
      }
      do { return try await transport.post(packet) } catch RelayFailure.refused {
        if state.subscriptions.removeValue(forKey: device) != nil { save() }
        throw RelayFailure.refused
      } catch RelayFailure.limited { throw RelayFailure.limited } catch {
        guard attempt < attempts else { throw RelayFailure.unavailable }
        try await Task.sleep(for: .seconds(attempt * 2))
      }
    }
    throw RelayFailure.unavailable
  }

  private func dispatch(
    _ message: RelayMessage, topic: AlertTopic? = nil, to selection: Set<String>? = nil
  ) async {
    let ids = selection ?? Set(state.subscriptions.keys)
    await withTaskGroup(of: (String, RelayReceipt?).self) { group in
      for device in ids {
        var packet = message
        if let topic, state.options?[device]?.allows(topic) == false {
          // The ordinary push is muted. Send only a necessary Live Activity change,
          // with no event identifier or alert topic, to this phone.
          guard message.activity != nil else { continue }
          packet.kind = "progress"
          packet.eventID = nil
          packet.id = UUID()
        }
        group.addTask { [packet] in (device, try? await self.send(packet, to: device)) }
      }
      for await (device, receipt) in group {
        guard let receipt else {
          logger.notice("An optional notification could not be delivered.")
          continue
        }
        guard message.activity == "start", message.run == state.run, paired(device),
          state.subscriptions[device] != nil
        else { continue }
        state.subscriptions[device] = Subscription(channel: receipt.channel, joined: state.run)
        save()
      }
    }
  }

  func drying() async {
    await prune()
    await dispatch(.init(kind: "drying"), topic: .autoDry)
  }

  func handle(_ event: PrinterEvent, snapshot: PrinterSnapshot?, now: Date = .now) async {
    await prune()
    guard !state.subscriptions.isEmpty else { return }
    let list = snapshot.map { state.planner.handle(event, snapshot: $0, now: now) } ?? []
    let isRunout = event.kind == .paused && event.code == "runout"
    var alert = RelayMessage(kind: isRunout ? "filamentRunout" : event.kind.rawValue)
    alert.eventID = UUID(uuidString: event.id)
    if let eventID = alert.eventID { alert.id = eventID }
    guard !list.isEmpty else {
      await dispatch(alert, topic: AlertTopic(event))
      return
    }
    for (i, change) in list.enumerated() {
      let last = i == list.count - 1
      await publish(change, with: last ? alert : .init(kind: "progress"), now: now,
                    topic: last ? AlertTopic(event) : nil)
    }
  }

  func progress(_ snapshot: PrinterSnapshot, now: Date = .now) async {
    guard !state.subscriptions.isEmpty else { return }
    if !reconciled {
      reconciled = true
      let changes = state.planner.reconcile(snapshot, now: now)
      for change in changes { await publish(change, with: .init(kind: "progress"), now: now) }
    }
    guard snapshot.isPrinting else { return }
    if state.planner.active == nil
      || (state.began.map { now.timeIntervalSince($0) > 7.8 * 3600 } ?? true)
    {
      // Late opt-in and long prints should both get a current activity,
      // without pretending a new print just started.
      let synthetic = PrinterEvent(
        kind: .started, at: now, jobName: snapshot.jobName, taskID: snapshot.taskID)
      let changes = state.planner.handle(synthetic, snapshot: snapshot, now: now)
      for change in changes { await publish(change, with: .init(kind: "progress"), now: now) }
      return
    }
    let missing = Set(
      state.subscriptions.compactMap { $0.value.joined != state.run ? $0.key : nil })
    if let run = state.run, !missing.isEmpty {
      var join = RelayMessage(kind: "progress")
      join.attach("start", .init(snapshot, now: now), run: run)
      await dispatch(join, to: missing)
    }
    let changes = state.planner.progress(snapshot, now: now)
    for change in changes { await publish(change, with: .init(kind: "progress"), now: now) }
  }

  private func publish(
    _ change: ActivityPlanner.Push, with base: RelayMessage, now: Date, topic: AlertTopic? = nil
  ) async {
    var message = base
    switch change {
    case .start(_, let value, _):
      let run = UUID()
      state.run = run
      state.began = now
      message.attach("start", value, run: run)
    case .update(let value, _):
      // A warning can arrive in the last report of a job. Keep its alert
      // separate from the terminal activity, which is handled by the end event.
      if let run = state.run, ![.finished, .failed, .canceled].contains(value.phase) {
        message.attach("update", value, run: run)
      }
    case .end(var value, _):
      if ![.finished, .failed, .canceled].contains(value.phase) { value.phase = .canceled }
      if let run = state.run { message.attach("end", value, run: run) }
      state.run = nil
      state.began = nil
      for key in state.subscriptions.keys { state.subscriptions[key] = Subscription() }
    }
    save()
    if message.activity != nil || base.kind != "progress" { await dispatch(message, topic: topic) }
  }
}

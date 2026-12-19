import AsyncHTTPClient
import BambuKit
import Crypto
import Foundation
import Logging
import NIOCore

enum RelayFailure: Error, Equatable { case unavailable, refused, limited, disabled }

struct RelayReceipt: Codable, Sendable {
  var channel: String?
  var scope: String?
  var supportsAttention: Bool?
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
  var scope: String?
  var id = UUID()
  var at = Int(Date.now.timeIntervalSince1970)
  var eventID: UUID?
  var activity: String?
  var run: UUID?
  var phase: String?
  var attention: PrintActivityAttributes.ContentState.Attention?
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
    // Closed set of categories only, never local warning text or codes.
    attention = action == "end" ? nil : progress.attention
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
    var result = try Self.receipt(
      code: Int(response.status.code), type: response.headers.first(name: "content-type"),
      data: Data(buffer.readableBytesView))
    result.supportsAttention = response.headers.first(name: "x-clawprint-activity-attention") == "1"
    return result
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
    var scope: String?
    var channel: String?
    var joined: UUID?
    var suspended: Bool?
    var expired: Bool?
    var revision: UUID?
    var override: AlertOptions?
    var retryAt: Date?
  }

  /// Persist only the old subscription's opaque routing identifiers. A retry can
  /// end that run or forget that grant, never cancel a newly started activity.
  private struct Retirement: Codable, Equatable {
    let device: String
    let kind: String
    var scope: String?
    var run: UUID?
  }

  private struct State: Codable {
    var pending: [UUID: Retirement]?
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
  private let binding: PrinterScope?
  private let enrollment: NotificationRelay?
  private var state: State
  private let logger = Logger(label: "notifications")
  private var reconciled = false
  private var draining = false
  private var retryAfter = Date.distantPast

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

  init(directory: URL, transport: any RelayTransport, installation: URL? = nil,
       binding: PrinterScope? = nil, enrollment: NotificationRelay? = nil) throws {
    guard (binding == nil) == (enrollment == nil), binding?.legacy != true else { throw RelayFailure.disabled }
    self.binding = binding
    self.enrollment = enrollment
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
    return Settings(route: try route(device), enabled: active(device))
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

  private func active(_ device: String) -> Bool {
    paired(device) && state.subscriptions[device] != nil && state.subscriptions[device]?.expired != true
  }

  private func present(_ device: String) -> Bool { state.subscriptions[device] != nil }

  func needsRenewal(_ token: String) -> Bool {
    state.subscriptions[Pairing.digest(token)]?.expired == true
  }

  private func defaults(_ device: String) -> AlertOptions {
    state.options?[device] ?? AlertOptions()
  }

  private func approvedScope(_ device: String) -> String? {
    binding?.notificationScope(principal: Pairing.digest("device-" + device))
  }

  private func valid(_ device: String, expected: String?) async -> Bool {
    guard paired(device) else { return false }
    guard let enrollment else { return expected == nil }
    guard let expected, await enrollment.active(device) else { return false }
    return expected == approvedScope(device)
  }

  /// Edits only the caller's own notification preference. The relay separately
  /// verifies this phone signed the additional scope in its enrollment.
  func preference(for token: String, input: PrinterNotificationRequest) async throws -> PrinterNotificationState {
    let device = Pairing.digest(token)
    if binding == nil {
      guard input.scope == "original", input.deviceToken == nil, paired(device) else { throw RelayFailure.disabled }
      var record = state.subscriptions[device]
      if input.enabled != nil || input.inherit == true || input.options != nil {
        guard var selected = record else { throw RelayFailure.disabled }
        if let enabled = input.enabled {
          selected.suspended = !enabled
          if !enabled {
            selected.channel = nil
            selected.joined = nil
            selected.retryAt = nil
          }
        } else {
          guard selected.suspended != true else { throw RelayFailure.disabled }
          selected.override = input.inherit == true ? nil : input.options
        }
        let before = state
        if input.enabled == false, let run = state.run ?? record?.joined {
          enqueue(.init(device: device, kind: "retire", run: run))
        }
        state.subscriptions[device] = selected
        do { try persist() } catch { state = before; throw error }
        record = selected
        if input.enabled == false { await flush() }
      }
      return .init(scope: input.scope, registered: active(device), enabled: active(device) && record?.suspended != true,
                   inherited: record?.override == nil, options: record?.override ?? defaults(device))
    }
    guard let enrollment, input.deviceToken == nil,
          let scope = approvedScope(device), input.scope == scope, paired(device)
    else { throw RelayFailure.disabled }
    if let enabled = input.enabled {
      if enabled { try await enable(token) }
      else { try await disable(token) }
    }
    let registered = await enrollment.active(device)
    let enabled = registered && active(device) && state.subscriptions[device]?.scope == scope
    if input.inherit == true || input.options != nil {
      guard enabled else { throw RelayFailure.disabled }
      let previous = state.options
      var options = previous ?? [:]
      options[device] = input.inherit == true ? nil : input.options
      state.options = options
      do { try persist() } catch { state.options = previous; throw error }
    }
    let defaults = await enrollment.defaults(device)
    guard paired(device), approvedScope(device) == scope else { throw RelayFailure.disabled }
    return .init(scope: scope, registered: registered, enabled: enabled,
                 inherited: !enabled || state.options?[device] == nil,
                 options: enabled ? state.options?[device] ?? defaults : defaults)
  }

  func enable(_ token: String) async throws {
    let device = Pairing.digest(token)
    let scope = approvedScope(device)
    guard await valid(device, expected: scope) else { throw RelayFailure.disabled }
    let current = state.subscriptions[device]?.revision
    let receipt = try await send(.init(kind: "verify", scope: scope), to: device)
    guard receipt.scope == scope, await valid(device, expected: scope), current == state.subscriptions[device]?.revision else { throw RelayFailure.disabled }
    if state.subscriptions.isEmpty {
      // A different job might have started while every phone was opted out.
      state = State(pending: state.pending, options: state.options)
      reconciled = false
    }
    let previous = state.subscriptions[device]
    if previous?.scope != scope { state.options?[device] = nil }
    if previous == nil || previous?.scope != scope {
      state.subscriptions[device] = Subscription(scope: scope)
    } else if previous?.channel == nil {
      // Token renewal can restore a previously unavailable push-to-start token.
      state.subscriptions[device]?.joined = nil
      state.subscriptions[device]?.retryAt = nil
    }
    state.subscriptions[device]?.expired = nil
    state.subscriptions[device]?.revision = UUID()
    do { try persist() } catch {
      state.subscriptions[device] = previous
      throw error
    }
  }

  func disable(_ token: String) async throws {
    let device = Pairing.digest(token)
    let before = state
    if let previous = state.subscriptions.removeValue(forKey: device) { forget(device, subscription: previous) }
    if !paired(device) { state.options?[device] = nil }
    do { try persist() } catch { state = before; throw error }
    await flush()
  }

  func test(_ token: String) async throws {
    _ = try await send(.init(kind: "test"), to: Pairing.digest(token))
  }

  func channel(_ token: String, for printer: PrinterSnapshot) async -> String? {
    await activity(token, for: printer)?.channel
  }

  func activity(_ token: String, for printer: PrinterSnapshot) async -> (channel: String, run: String)? {
    let device = Pairing.digest(token)
    guard printer.isPrinting, let active = state.planner.active, self.active(device),
      let value = state.subscriptions[device], value.suspended != true, await valid(device, expected: value.scope),
      state.subscriptions[device]?.channel == value.channel, value.joined == state.run
    else { return nil }
    if let expected = state.planner.activeTaskID, let now = printer.taskID {
      guard expected == now else { return nil }
    } else if active.jobName != printer.jobName {
      return nil
    }
    guard let channel = value.channel, let run = value.joined else { return nil }
    return (channel, run.uuidString)
  }

  /// Inactive machines have no monitor tick. An accepted start can have
  /// lost its response, so include the planned run even without a channel.
  @discardableResult
  func retirePrinter() async -> Bool {
    let before = state
    for (device, value) in state.subscriptions {
      if binding != nil || !paired(device) {
        state.subscriptions[device] = nil
        state.options?[device] = nil
        forget(device, subscription: value)
      } else {
        if let run = state.run ?? value.joined {
          enqueue(.init(device: device, kind: "retire", run: run))
        }
        state.subscriptions[device]?.channel = nil
        state.subscriptions[device]?.joined = nil
        state.subscriptions[device]?.retryAt = nil
      }
    }
    state.planner = ActivityPlanner()
    state.run = nil
    state.began = nil
    do { try persist() } catch { state = before; return false }
    return await flush()
  }

  private func prune() async {
    var changed = false
    for (device, previous) in state.subscriptions {
      // Only losing the pairing or grant discards the user's choices.
      let registered = await enrollment?.present(device) ?? true
      if !registered || !paired(device) || previous.scope != approvedScope(device),
         state.subscriptions[device]?.revision == previous.revision {
        state.subscriptions[device] = nil
        state.options?[device] = nil
        forget(device, subscription: previous)
        changed = true
      }
    }
    for id in state.options?.keys.filter({ !paired($0) }) ?? [] {
      state.options?[id] = nil
      changed = true
    }
    if changed { save() }
    await flush()
  }

  private func forget(_ device: String, subscription: Subscription) {
    if binding != nil {
      guard let scope = subscription.scope else { return }
      enqueue(.init(device: device, kind: "unfollow", scope: scope))
    } else {
      enqueue(.init(device: device, kind: "revoke"))
    }
  }

  private func enqueue(_ item: Retirement) {
    guard state.pending?.values.contains(item) != true else { return }
    if state.pending == nil { state.pending = [:] }
    state.pending?[UUID()] = item
    retryAfter = .distantPast
  }

  /// Use the same message ID on every retry. A new registration with the
  /// same route supersedes unsent withdrawals for that exact subscription.
  @discardableResult
  private func flush() async -> Bool {
    guard state.pending?.isEmpty == false else { return true }
    guard !draining, Date.now >= retryAfter else { return false }
    draining = true
    retryAfter = Date.now.addingTimeInterval(30)
    defer { draining = false }
    for (id, item) in state.pending ?? [:] {
      guard !Task.isCancelled else { return false }
      if let current = state.subscriptions[item.device], current.scope == item.scope,
         item.kind != "retire" || (state.run == item.run && current.suspended != true) {
        state.pending?[id] = nil
        continue
      }
      do {
        let message = RelayMessage(kind: item.kind, scope: item.scope, id: id, run: item.run)
        _ = try await send(message, to: item.device)
      } catch RelayFailure.refused {
        // The signed route or grant has already gone away.
      } catch { continue }
      state.pending?[id] = nil
    }
    save()
    return state.pending?.isEmpty != false
  }

  // One fixed relay origin. Negotiate before adding a field older relays
  // reject, including the first update after this server has restarted.
  private var supportsAttention: Bool?

  private func send(_ input: RelayMessage, to device: String) async throws -> RelayReceipt {
    var message = input
    if binding != nil && message.scope == nil {
      guard let scope = state.subscriptions[device]?.scope else { throw RelayFailure.disabled }
      message.scope = scope
    }
    if message.attention != nil {
      if supportsAttention == nil {
        _ = try? await send(.init(kind: "verify", scope: message.scope), to: device)
      }
      if supportsAttention != true { message.attention = nil }
    }
    let data = try JSONEncoder().encode(message)
    let packet = RelayEnvelope(
      route: try route(device), data: data, signature: try signer(device).signature(for: data))
    let revision = state.subscriptions[device]?.revision
    let attempts = ["test", "verify", "revoke", "unfollow", "retire"].contains(message.kind) ? 1 : 3
    for attempt in 1...attempts {
      try Task.checkCancellation()
      if !["revoke", "unfollow", "retire"].contains(message.kind) {
        guard await valid(device, expected: message.scope),
              ["verify", "test"].contains(message.kind) || state.subscriptions[device]?.suspended != true,
              message.kind == "verify" || (active(device) && state.subscriptions[device]?.revision == revision && state.subscriptions[device]?.scope == message.scope) else {
          throw RelayFailure.disabled
        }
      }
      do {
        let receipt = try await transport.post(packet)
        supportsAttention = receipt.supportsAttention == true
        return receipt
      } catch RelayFailure.refused {
        if !["unfollow", "revoke", "retire"].contains(message.kind),
           state.subscriptions[device]?.scope == message.scope, state.subscriptions[device] != nil,
           state.subscriptions[device]?.revision == revision {
          state.subscriptions[device]?.expired = true
          state.subscriptions[device]?.channel = nil
          state.subscriptions[device]?.joined = nil
          save()
        }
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
    let pending = state.subscriptions
    let ids = selection ?? Set(pending.keys)
    await withTaskGroup(of: (String, RelayReceipt?).self) { group in
      for device in ids {
        var packet = message
        guard let subscription = pending[device], subscription.suspended != true, subscription.expired != true else { continue }
        if message.activity == "start" { state.subscriptions[device]?.retryAt = .now.addingTimeInterval(90) }
        packet.scope = subscription.scope
        let defaults = await enrollment?.defaults(device)
        if let topic, (subscription.override ?? state.options?[device] ?? defaults)?.allows(topic) == false {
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
        if message.activity == "end", let run = message.run {
          let done = Retirement(device: device, kind: "retire", scope: pending[device]?.scope, run: run)
          state.pending = state.pending?.filter { $0.value != done }
          save()
        }
        guard message.activity == "start", message.run == state.run, paired(device),
          state.subscriptions[device]?.suspended != true,
          state.subscriptions[device] != nil, state.subscriptions[device]?.revision == pending[device]?.revision,
          await valid(device, expected: pending[device]?.scope)
        else { continue }
        state.subscriptions[device]?.channel = receipt.channel
        state.subscriptions[device]?.joined = receipt.channel == nil ? nil : message.run
        state.subscriptions[device]?.retryAt = receipt.channel == nil ? Date.now.addingTimeInterval(300) : nil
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
    // The relay acknowledges a delivered alert even if a simultaneous
    // activity broadcast failed. Keep updates independent so they can retry
    // without re-alerting, including when this phone muted the ordinary push.
    if case .update = list.first {
      await dispatch(alert, topic: AlertTopic(event))
      for change in list { await publish(change, with: .init(kind: "progress"), now: now) }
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
      state.subscriptions.compactMap { device, receipt in
        receipt.suspended != true && receipt.expired != true && receipt.joined != state.run && (receipt.retryAt ?? .distantPast) <= Date.now
          ? device : nil
      })
    if let run = state.run, !missing.isEmpty {
      var join = RelayMessage(kind: "progress")
      join.attach("start", state.planner.current(snapshot, now: now), run: run)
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
      if let run = state.run {
        message.attach("end", value, run: run)
        // Preserve a cleanup-only retry before forgetting the active job.
        // This never replays the user's ordinary completion alert.
        for (device, subscription) in state.subscriptions where subscription.suspended != true {
          enqueue(.init(device: device, kind: "retire", scope: subscription.scope, run: run))
        }
      }
      state.run = nil
      state.began = nil
      for key in state.subscriptions.keys {
        state.subscriptions[key]?.channel = nil
        state.subscriptions[key]?.joined = nil
        state.subscriptions[key]?.retryAt = nil
      }
    }
    save()
    if message.activity != nil || base.kind != "progress" { await dispatch(message, topic: topic) }
  }
}

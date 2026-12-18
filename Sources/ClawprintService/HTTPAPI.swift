import AsyncHTTPClient
import BambuKit
import Crypto
import Foundation
import Hummingbird
import NIOCore

/// The service's HTTP API for the app (see `ClawprintAPI` in BambuKit for the types).
///
/// Every `/v1` route needs `Authorization: Bearer <api token>`. The camera lives under
/// `/camera/<camera key>/...`, a key derived from the token, because AVPlayer can't send
/// headers and the HLS playlist's relative links keep the key in the path.
public struct HTTPAPI: Sendable {
    public var apiToken: String
    public var pairing: Pairing?
    public var viewers: Viewers?
    public var webDirectory: URL?
    public var behindProxy = false
    public var unitNames: [String:String] = [:]
    public var relay: NotificationRelay?
    public var name = "H2C"
    public var commandsEnabled = true
    public var pushesEnabled = true
    public var usageEnabled = false
    public var monitor: Monitor
    public var store: DeviceStore
    public var camera: Camera?
    public var eventLog: EventLog
    public var filament: FilamentStore?
    public var sendCommand: @Sendable (PrinterCommand) async throws -> Void
    /// Told of each registration (the push coordinator catches up a late activity token).
    public var onRegister: @Sendable (Device) async -> Void

    public init(apiToken: String, monitor: Monitor, store: DeviceStore, camera: Camera?, eventLog: EventLog,
                filament: FilamentStore? = nil,
                sendCommand: @escaping @Sendable (PrinterCommand) async throws -> Void,
                onRegister: @escaping @Sendable (Device) async -> Void = { _ in }) {
        self.apiToken = apiToken
        self.monitor = monitor
        self.store = store
        self.camera = camera
        self.eventLog = eventLog
        self.filament = filament
        self.sendCommand = sendCommand
        self.onRegister = onRegister
    }

    /// The header an alert's button sends: the print run the alert was about.
    public static let taskHeader = "x-clawprint-task"

    /// Why a command shouldn't go to the printer as it is now, or nil. Pause, resume and stop
    /// only make sense in some states, and one from an alert must be for the current print.
    public static func refusal(for command: PrinterCommand, printer: PrinterSnapshot?, alertTask: String?) -> String? {
        // Only when both are known: a report can say task_id "0" mid-print, which isn't a different print.
        if let alertTask, let current = printer?.taskID, current != alertTask {
            return "That alert was about an earlier print, so nothing was sent."
        }
        let state = printer?.gcodeState
        switch command {
        case .setMaterial(let change): return change.refusal(printer)
        case .pause where ![.running, .prepare].contains(state): return "The printer isn't printing."
        case .resume where state != .pause: return "The print isn't paused."
        case .stop where printer?.isPrinting != true: return "There's no print to stop."
        default: return nil
        }
    }

    /// The camera key: a hash of the API token, so it needs no storing and changes with it.
    public var cameraKey: String {
        SHA256.hash(data: Data("clawprint-camera:\(apiToken)".utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    public func router() -> Router<BasicRequestContext> {
        let router = Router(context: BasicRequestContext.self)
        let api = self

        if let viewers { addViewerRoutes(router, viewers: viewers) }
        router.get("/health") { _, _ in "ok" }

        if let pairing {
            router.post("pair") { request, _ in
                guard let invitation = try? JSONDecoder().decode([String:String].self, from: await body(request))["invite"],
                      let token = try await pairing.redeem(invitation) else {
                    return Response(status: .unauthorized)
                }
                var response = try json(["token": token])
                response.headers[.cacheControl] = "no-store"
                return response
            }
        }
        let v1 = router.group("v1").add(middleware: BearerAuth(token: apiToken, pairing: pairing))

        if let relay = api.relay, api.pairing != nil {
            v1.get("relay") { request, _ in
                let token = String((request.headers[.authorization] ?? "").dropFirst(7))
                return try json(await relay.settings(token))
            }
            v1.post("relay/:operation") { request, context in
                let token = String((request.headers[.authorization] ?? "").dropFirst(7))
                let operation = try context.parameters.require("operation")
                do {
                    switch operation {
                    case "enable": try await relay.enable(token)
                    case "disable": try await relay.disable(token)
                    case "test": try await relay.test(token)
                    default: return Response(status: .notFound)
                    }
                    return try json(await relay.settings(token))
                } catch RelayFailure.limited {
                    return try json(ClawprintAPI.Problem(error: "Wait a moment and try again."),status: .tooManyRequests)
                } catch RelayFailure.refused, RelayFailure.disabled {
                    return try json(ClawprintAPI.Problem(error: "Enable notifications again on this phone."),status: .conflict)
                } catch {
                    return try json(ClawprintAPI.Problem(error: "Couldn’t reach the notification service."),status: .serviceUnavailable)
                }
            }
        }

        // Using a body keeps legacy device identifiers out of URLs and access logs.
        // Paired installations always derive the identity from the bearer.
        v1.post("notification-options") { request, _ in
            guard let input = try? ClawprintAPI.decoder.decode(
                ClawprintAPI.AlertRequest.self, from: try await body(request)
            ) else { return Response(status: .badRequest) }
            do {
                if api.pairing != nil {
                    guard let relay = api.relay else { return Response(status: .notFound) }
                    guard input.deviceToken == nil else { return Response(status: .badRequest) }
                    let token = String((request.headers[.authorization] ?? "").dropFirst(7))
                    return try json(await relay.notificationOptions(for: token, updating: input.options))
                }
                guard api.pushesEnabled else { return Response(status: .notFound) }
                guard let token = input.deviceToken, !token.isEmpty else { return Response(status: .badRequest) }
                guard let saved = try await api.store.notificationOptions(for: token, updating: input.options) else {
                    return try json(ClawprintAPI.Problem(error: "Register this phone for notifications first."), status: .conflict)
                }
                return try json(saved)
            } catch RelayFailure.disabled {
                return Response(status: .unauthorized)
            } catch {
                return try json(ClawprintAPI.Problem(error: "Couldn’t save your alert choices."), status: .serviceUnavailable)
            }
        }

        v1.get("state") { request, _ in
            let token = String((request.headers[.authorization] ?? "").dropFirst(7))
            let key = Pairing.digest("clawprint-camera:" + token).prefix(32)
            let report = await api.monitor.report
            var status = ClawprintAPI.Status(
                printer: report.printer,
                online: report.recent(at:.now,within:120),
                lastReportAt: report.last,
                cameraPath: "/camera/\(key)/stream.m3u8",
                framePath: "/camera/\(key)/frame.jpeg"
            )
            status.printerName = api.name
            status.printerAlerts = report.alerts
            status.supportsAlertOptions = api.pairing == nil ? api.pushesEnabled : api.relay != nil
            status.firstLayerChecked = report.firstLayerChecked
            status.printer?.cameraURL = nil
            status.printer?.jobFile = nil
            var features = ["inventory"]
            if api.camera != nil { features.append("camera") }
            if api.commandsEnabled { features.append("controls") }
            if api.pushesEnabled { features.append("push") }
            if api.usageEnabled { features.append("usage") }
            if api.relay != nil && api.pairing != nil { features.append(HostedRelay.feature) }
            // Existing reverse-proxy deployments have their own rack labels and
            // support the entire legacy feature set. Preserve that client contract.
            let legacy = api.pairing == nil && api.commandsEnabled && api.pushesEnabled && api.usageEnabled
            status.serverFeatures = legacy ? nil : features
            if status.online, let printer = status.printer,
               let value = request.headers.first(where: { $0.name.canonicalName == "x-clawprint-apns" })?.value,
               let environment = APNsEnvironment(rawValue: value) {
                if let relay = api.relay {
                    status.activityChannel = await relay.channel(token, for: printer)
                } else {
                    status.activityChannel = await api.store.state.channel(for: printer, environment: environment)
                }
            }
            status.filament = await api.filament?.view
            if let snapshot = status.printer, snapshot.gcodeState == .finish {
                status.pickedUp = await api.filament?.collected(snapshot)
            }
            return try json(status)
        }

        v1.post("alerts") { request, _ in
            guard let change = try? ClawprintAPI.decoder.decode(ClawprintAPI.AlertChange.self, from: try await body(request)) else {
                return try json(ClawprintAPI.Problem(error:"Invalid alert."),status:.badRequest)
            }
            do {
                try await api.monitor.setAlert(change)
                return Response(status:.noContent)
            } catch let error as InventoryConflict {
                return try json(ClawprintAPI.Problem(error:error.description),status:.conflict)
            }
        }

        v1.post("filament") { request, _ in
            guard let store = api.filament else { return Response(status: .notFound) }
            guard let change = try? ClawprintAPI.decoder.decode(Filament.Edit.self, from: try await body(request)) else {
                return try json(ClawprintAPI.Problem(error:"Invalid settings."), status:.badRequest)
            }
            guard let p = await api.monitor.snapshot, let last = await api.monitor.lastReportAt,
                  Date.now.timeIntervalSince(last) < 30 else {
                return try json(ClawprintAPI.Problem(error:"Waiting for a fresh printer report."), status:.conflict)
            }
            do {
                if !api.commandsEnabled && (change.action == .queueProfile || change.action == .resume ||
                    (change.action == .drying && change.enabled == true)) {
                    throw InventoryConflict("Printer controls are disabled on this server.")
                }
                if !api.usageEnabled && change.action == .deduct && change.enabled == true {
                    throw InventoryConflict("Print file accounting is disabled on this server.")
                }
                try await store.edit(change, p)
                return try json(await store.view)
            } catch let error as InventoryConflict {
                return try json(ClawprintAPI.Problem(error:error.description), status:.conflict)
            } catch {
                return try json(ClawprintAPI.Problem(error:"Could not save filament settings."), status:.internalServerError)
            }
        }

        v1.post("commands") { request, context in
            guard api.commandsEnabled else {
                return try json(ClawprintAPI.Problem(error: "Printer controls are disabled on this server."),status: .forbidden)
            }
            if api.pairing != nil {
                guard let last = await api.monitor.lastReportAt, Date.now.timeIntervalSince(last) < 12 else {
                    return try json(ClawprintAPI.Problem(error: "Wait for fresh printer status."),status: .conflict)
                }
            }
            let command: PrinterCommand
            do {
                command = try ClawprintAPI.decoder.decode(PrinterCommand.self, from: try await body(request))
            } catch {
                return try json(ClawprintAPI.Problem(error: "Not a command: \(error)"), status: .badRequest)
            }
            if let reason = Self.refusal(for: command, printer: await api.monitor.snapshot,
                                         alertTask: request.headers.first { $0.name.canonicalName == Self.taskHeader }?.value) {
                return try json(ClawprintAPI.Problem(error: reason), status: .conflict)
            }
            do {
                _ = try command.payload(sequenceID: "0") // validate before sending
                if case let .setMaterial(change) = command {
                    guard let store = api.filament, let stamp = await api.monitor.lastReportAt,
                          Date.now.timeIntervalSince(stamp) < 10, change.refusal(await api.monitor.snapshot) == nil else {
                        return try json(ClawprintAPI.Problem(error:"Wait for a current idle printer report."), status:.conflict)
                    }
                    do { try await store.beginMaterial(change) }
                    catch { return try json(ClawprintAPI.Problem(error:"Cannot start this change. Check again in 30 seconds."), status:.conflict) }
                }
                if case let .stopDrying(id) = command { try await api.filament?.manualStop(id) }
                try await api.sendCommand(command)
                return try json(["sent": true], status: .accepted)
            } catch let error as PrinterCommand.ValidationError {
                return try json(ClawprintAPI.Problem(error: error.description), status: .badRequest)
            } catch {
                return try json(ClawprintAPI.Problem(error: "The printer isn't connected."), status: .serviceUnavailable)
            }
        }

        if let pairing {
            v1.delete("pairing") { request, _ in
                let token = String((request.headers[.authorization] ?? "").dropFirst(7))
                try await pairing.revoke(token)
                try? await api.relay?.disable(token)
                return Response(status: .noContent)
            }
        }

        v1.post("devices") { request, _ in
            guard api.pushesEnabled else { return Response(status: .noContent) }
            guard let r = try? ClawprintAPI.decoder.decode(ClawprintAPI.DeviceRegistration.self, from: try await body(request)),
                  let environment = APNsEnvironment(rawValue: r.environment), Self.isToken(r.token)
            else { return try json(ClawprintAPI.Problem(error: "Not a device registration."), status: .badRequest) }
            let device = Device(token: r.token, environment: environment, name: r.name,
                                pushToStartToken: r.pushToStartToken, activityToken: r.activityToken)
            try await api.store.register(device)
            await api.onRegister(device)
            return try json(["registered": true])
        }

        v1.delete("devices/:token") { _, context in
            let token = try context.parameters.require("token")
            try await api.store.remove(token: token)
            return Response(status: .noContent)
        }

        v1.get("events") { request, _ in
            let limit = request.uri.queryParameters.get("limit", as: Int.self) ?? 50
            var events = (try? await api.eventLog.all()) ?? []
            // Clients predating the two new enum cases reject the entire feed
            // on a single unknown kind. Keep their existing alert history usable.
            if request.uri.queryParameters.get("extended") != "1" {
                events = events.compactMap { item in
                    var e = item
                    if e.kind == .resumed { return nil }
                    if e.kind == .filamentShortage { e.kind = .hmsWarning }
                    return e
                }
            }
            return try json(Array(events.suffix(max(1, min(limit, 500))).reversed()))
        }

        // The still kept for an event, or a live frame. Bearer-authenticated (the Notification
        // Service Extension has the token).
        v1.get("snapshot.jpg") { request, _ in
            guard let camera = api.camera else { return Response(status: .notFound) }
            if let id = request.uri.queryParameters.get("event") {
                if let data = await camera.keptFrame(for: id) { return jpeg(data) }
                return Response(status: .notFound)
            }
            return jpeg(try await camera.frame())
        }

        // Camera: /camera/<key>/stream.m3u8, its HLS segments, and frame.jpeg, from go2rtc.
        router.get("camera/:key/**") { request, context in
            guard api.camera != nil else { return Response(status: .notFound) }
            let requested = try context.parameters.require("key")
            if let pairing = api.pairing {
                guard await pairing.allowsCamera(requested) else { return Response(status: .unauthorized) }
            } else if !constantTimeEqual(requested, api.cameraKey) { return Response(status: .unauthorized) }
            let rest = context.parameters.getCatchAll().joined(separator: "/")
            return try await api.video(rest, query: request.uri.query)
        }

        return router
    }

    static func isToken(_ s: String) -> Bool { (32...200).contains(s.count) && s.allSatisfy(\.isHexDigit) }

}

/// For go2rtc: never follows a redirect, and a stalled body times out.
public let noRedirectClient = HTTPClient(eventLoopGroupProvider: .singleton,
                                  configuration: .init(redirectConfiguration: .disallow,
                                                       timeout: .init(connect: .seconds(5), read: .seconds(30))))

struct BearerAuth<Context: RequestContext>: RouterMiddleware {
    let token: String
    let pairing: Pairing?
    func handle(_ request: Request, context: Context, next: (Request, Context) async throws -> Response) async throws -> Response {
        guard let header = request.headers[.authorization], header.hasPrefix("Bearer ") else { return Response(status: .unauthorized) }
        let supplied = String(header.dropFirst(7))
        if let pairing {
            guard await pairing.allows(supplied) else { return Response(status: .unauthorized) }
        } else if token.isEmpty || !constantTimeEqual(supplied, token) { return Response(status: .unauthorized) }
        return try await next(request, context)
    }
}

func constantTimeEqual(_ a: String, _ b: String) -> Bool {
    let x = Array(a.utf8), y = Array(b.utf8)
    guard x.count == y.count else { return false }
    return zip(x, y).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
}

private func body(_ request: Request) async throws -> Data {
    Data(try await request.body.collect(upTo: 64 * 1024).readableBytesView)
}

func json<T: Encodable>(_ value: T, status: HTTPResponse.Status = .ok) throws -> Response {
    let data = try ClawprintAPI.encoder.encode(value)
    return Response(status: status, headers: [.contentType: "application/json", .cacheControl: "no-store"], body: .init(byteBuffer: ByteBuffer(bytes: data)))
}

private func jpeg(_ data: Data) -> Response {
    Response(status: .ok, headers: [.contentType: "image/jpeg", .cacheControl: "private, max-age=60"],
             body: .init(byteBuffer: ByteBuffer(bytes: data)))
}

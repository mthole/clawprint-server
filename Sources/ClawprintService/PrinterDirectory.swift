import BambuKit
import Foundation
import Hummingbird
import NIOCore

/// The overview is an allowlist. Never return the manifest, hidden machines,
/// credentials, serials, internal hosts, raw MQTT payloads or per-client grants.
struct PrinterSummary: Encodable, Sendable {
    let id: String
    let legacy: Bool
    let name: String
    var label: String
    let online: Bool
    let lastReport: Int?
    let state: String?
    let job: String?
    let percent: Int?
    let minutes: Int?
    let issue: String?
    let camera: Bool
    let writable: Bool
    let controls: Bool
    let usage: Bool
    let notifications: Bool
    let notificationScope: String?
    let notificationTransport: String?
    let personality: PrinterPersonality.Summary?

    init(_ api: HTTPAPI, permit: PrinterPermit, home: Bool) async {
        let r = await api.monitor.report
        id = permit.scope.id
        legacy = permit.scope.legacy
        name = api.name
        label = api.name
        online = r.recent(at: .now, within: 120)
        lastReport = r.last.map { Int($0.timeIntervalSince1970) }
        let p = online ? r.printer : nil
        let pickedUp: Bool
        if let p, p.gcodeState == .finish {
            pickedUp = await api.filament?.collected(p) == true
        } else { pickedUp = false }
        state = pickedUp ? "IDLE" : p?.gcodeState.raw
        let idle = state == "IDLE"
        job = home || idle ? nil : p?.jobName.map(PrintName.display)
        percent = idle ? nil : p?.percent
        minutes = p?.isPrinting == true ? p?.remainingMinutes : nil
        let active = r.alerts.filter { !$0.dismissed && $0.level != .info }
        let alert = active.first(where: { $0.level == .error }) ?? active.first
        issue = home || !online ? nil : alert?.message
        camera = api.camera != nil
        writable = permit.edit
        controls = permit.edit && api.commandsEnabled && r.recent(at: .now, within: 12)
        usage = permit.edit && api.usageEnabled
        personality = home ? nil : await api.personality?.summary
        let phone = !home && permit.principal.isPhone
        notifications = phone && (api.relay != nil || api.pushesEnabled)
        notificationTransport = notifications ? (api.pairing == nil ? "push" : HostedRelay.feature) : nil
        notificationScope = notifications ? permit.scope.notificationScope(principal: permit.principal.key) : nil
    }
}

struct PrinterList: Encodable {
    let instance: String
    let printers: [PrinterSummary]
    let setupClient: String?
    let setupAccess: PrinterSetupService.Access?
    let setupSession: String?
    var renewNotifications: Bool?

    init(_ apis: [HTTPAPI], for principal: PrinterPrincipal, instance: String, home: Bool = false) async {
        self.instance = instance
        setupClient = home ? nil : principal.setupClient
        setupAccess = home ? nil : apis.first?.setup?.access(principal)
        setupSession = home ? nil : apis.first?.setup?.session(principal)
        var visible = [PrinterSummary]()
        for api in apis {
            guard let permit = api.scope?.permit(principal) else { continue }
            let item = await PrinterSummary(api, permit: permit, home: home)
            if permit.valid() { visible.append(item) }
        }
        let names = Dictionary(grouping: visible, by: { $0.name.lowercased() })
        for i in visible.indices where (names[visible[i].name.lowercased()]?.count ?? 0) > 1 {
            visible[i].label += " · " + visible[i].id.prefix(6).uppercased()
        }
        printers = visible
    }
}

struct ScopedState: Encodable {
    let id: String
    let legacy: Bool
    let writable: Bool
    let target: String
    let activityRunID: String?
    let status: ClawprintAPI.Status
}

struct PrinterAuthorization: Sendable {
    var permit: PrinterPermit?
    var version: UUID?

    var lease: Monitor.Lease?

    func current() -> Bool { (permit?.valid(write: true) ?? true) && (lease?.current ?? true) }
    func requireCurrent() throws {
        if !current() { throw InventoryConflict("Printer status or access changed. Reopen this printer.") }
    }
}

extension HTTPAPI {
    func phone(_ request: Request) -> PrinterPrincipal {
        let token = String((request.headers[.authorization] ?? "").dropFirst(7))
        if let pairing { return pairing.principal(token) }
        return PrinterPrincipal(kind: "proxy", credential: token, canEdit: true)
    }

    func addDirectory(_ router: Router<BasicRequestContext>, printers: [HTTPAPI]) {
        let api = self
        let instance = viewers?.instanceID ?? ""
        let catalog = router.group("v2/printers").add(middleware: BearerAuth(token: apiToken, pairing: pairing))
        if let setup = api.setup {
            catalog.post("setup/:action") { request, context in
                guard api.isViewerTransport(request), request.headers[.origin] == nil else {
                    return Response(status: .forbidden)
                }
                return try await setup.respond(to: request, action: context.parameters.require("action"),
                                               client: api.phone(request), instance: instance)
            }
        }
        catalog.get("") { request, _ in
            let principal = api.phone(request)
            let token = String((request.headers[.authorization] ?? "").dropFirst(7))
            var list = await PrinterList(printers, for: principal, instance: instance)
            for endpoint in printers where endpoint.scope?.legacy == true || list.printers.contains(where: { $0.id == endpoint.scope?.id }) {
                if await endpoint.relay?.needsRenewal(token) == true { list.renewNotifications = true; break }
            }
            var response = try json(list)
            response.headers[.cacheControl] = "no-store"
            return response
        }
        for endpoint in printers {
            guard let scope = endpoint.scope, scope.record.active else { continue }
            let path = catalog.group(RouterPath(scope.id)).add(middleware: PrinterAuth(scope: scope, pairing: pairing))
            endpoint.addPrinterRoutes(path, scoped: true)
            endpoint.addNotificationRoute(path)
            endpoint.addPersonalityRoutes(path)
            path.get("camera/**") { request, context in
                let resource = context.parameters.getCatchAll().joined(separator: "/")
                return try await endpoint.video(resource, query: request.uri.query)
            }
        }
    }

    func authorization(_ request: Request, scoped: Bool) async throws -> PrinterAuthorization {
        guard scoped else {
            guard request.headers[.init("X-Clawprint-Target")!] == nil else { throw HTTPError(.conflict) }
            guard let scope else { return PrinterAuthorization() }
            guard let permit = scope.permit(phone(request)), permit.edit else { throw HTTPError(.notFound) }
            return PrinterAuthorization(permit: permit, version: await monitor.report.version)
        }
        guard let permit = scope?.permit(phone(request)) else { throw HTTPError(.notFound) }
        guard permit.edit else { throw HTTPError(.forbidden) }
        let report = await monitor.report
        let target = request.headers[.init("X-Clawprint-Target")!] ?? ""
        guard report.recent(at: .now, within: 12), constantTimeEqual(target, permit.target(version: report.version))
        else { throw HTTPError(.conflict, message: "Printer status changed. Review this printer again.") }
        return PrinterAuthorization(permit: permit, version: report.version)
    }

    func transmit(_ command: PrinterCommand, authorization: PrinterAuthorization) async throws {
        try authorization.requireCurrent()
        if let guardedSend {
            try await guardedSend(command, { authorization.current() })
        } else {
            try await sendCommand(command)
        }
    }
}

/// Authentication precedes this middleware. No valid client can distinguish an
/// ungranted machine from a missing one. Recheck after a slow camera response.
struct PrinterAuth<Context: RequestContext>: RouterMiddleware {
    let scope: PrinterScope
    let pairing: Pairing?

    func handle(_ request: Request, context: Context, next: (Request, Context) async throws -> Response) async throws -> Response {
        let token = String((request.headers[.authorization] ?? "").dropFirst(7))
        let client = pairing?.principal(token) ?? PrinterPrincipal(kind: "proxy", credential: token, canEdit: true)
        guard let grant = scope.permit(client) else { return Response(status: .notFound) }
        var result = try await next(request, context)
        guard grant.valid() else { return Response(status: .notFound) }
        result.headers[.init("X-Clawprint-Printer")!] = scope.id
        return result
    }
}

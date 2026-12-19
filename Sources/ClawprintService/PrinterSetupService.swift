import BambuKit
import Foundation
import Hummingbird
import Logging

/// The only fields accepted from either setup form. No URLs, ports, commands,
/// arbitrary recipients, grants or printer policies come from a client.
struct NewPrinter: Decodable, Sendable {
    var name: String
    var host: String
    var serial: String
    var code: String

    func validate(against catalog: PrinterManifest, config: Config, server: String?) throws {
        let address = host.split(separator: ".", omittingEmptySubsequences: false).compactMap { UInt8($0) }
        guard address.count == 4, address.map(String.init).joined(separator: ".") == host,
              address[0] == 10 || (address[0] == 172 && (16...31).contains(address[1]))
                || (address[0] == 192 && address[1] == 168)
                || (address[0] == 100 && (64...127).contains(address[1])),
              server != host, (1...40).contains(name.count), name == name.trimmingCharacters(in: .whitespacesAndNewlines),
              name.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }),
              [serial,code].allSatisfy({ (8...32).contains($0.utf8.count) && $0.utf8.allSatisfy(PrinterManifest.alphanumeric) })
        else { throw SetupFailure.invalid }
        let printers = catalog.printers.filter { !$0.removed }
        guard printers.count < 4 else { throw SetupFailure.limit }
        guard !printers.contains(where: {
            $0.serialDigest == PrinterRecord.digest(serial) || ($0.id == catalog.legacyPrinterID ? config.printerHost : $0.host) == host
        }) else { throw SetupFailure.duplicate }
    }
}

enum SetupFailure: Error, Equatable {
    case denied, invalid, duplicate, limit, busy, expired, unreachable, storage, changed

    var message: String {
        switch self {
        case .denied: "Setup access changed. Reopen Add printer."
        case .invalid: "Check the name, private IPv4 address, serial number and LAN access code."
        case .duplicate: "A printer already uses this serial number or IP address."
        case .limit: "This server already has four printers, including disabled printers."
        case .busy: "Setup is busy. Wait a moment and try again."
        case .expired: "This code is incorrect or expired. Check the browser for a new code."
        case .unreachable: "No matching report. Check the IP address, serial number, LAN access and code on the printer."
        case .storage: "Clawprint couldn’t save the printer. Check the server’s storage and try again."
        case .changed: "The connection changed. Reopen Add printer."
        }
    }
}

/// A setup owner is explicitly designated by the local operator. An approved
/// browser can add and view that owner's new printers during its current login.
/// It cannot approve other clients, edit inventory or enable machine controls.
struct SetupAuthority {
    let root: URL
    let proxyOwner: String?

    static func proxyKey(_ token: String?) -> String? {
        token.map { PrinterPrincipal(kind: "proxy", credential: $0, canEdit: false).key }
    }

    // The operator designation is only one part of the grant. Re-check the
    // phone credential too, including browser requests after an unpair or a
    // server restart with a changed shared token. Keep tokens out of the link.
    private func current(_ key: String) -> Bool {
        if let proxyOwner { return proxyOwner == key }
        let pairing = root.appendingPathComponent("pairing")
        guard let devices = try? FileManager.default.contentsOfDirectory(atPath: pairing.path) else { return false }
        return devices.contains { $0.hasPrefix("device-") && Pairing.digest($0) == key }
    }

    private var folder: URL { root.appendingPathComponent("setup", isDirectory: true) }

    struct Owner: Equatable, Codable, Sendable {
        let key: String
        let generation: String
    }

    func owner(_ key: String) -> Owner? {
        guard Pairing.valid(key),
              let value = try? String(contentsOf: folder.appendingPathComponent("owner-" + key), encoding: .utf8),
              PrinterRecord.validID(value), current(key) else { return nil }
        return Owner(key: key, generation: value)
    }

    func browser(_ key: String) -> Owner? {
        guard Pairing.valid(key),
              let data = try? Data(contentsOf: folder.appendingPathComponent("browser-" + key)),
              let saved = try? JSONDecoder().decode(Owner.self, from: data),
              owner(saved.key) == saved else { return nil }
        return saved
    }

    func allow(_ key: String, owner: Owner) throws {
        try JSONEncoder().encode(owner).write(to: folder.appendingPathComponent("browser-" + key), options: .atomic)
    }

    func identity(_ principal: PrinterPrincipal) -> Owner? {
        guard principal.valid() else { return nil }
        if principal.isPhone { return owner(principal.key) }
        return principal.isBrowser ? browser(principal.key) : nil
    }
}

actor PrinterSetupService {
    enum Access: String, Encodable { case owner, approved, request, operatorOnly }
    struct Pending {
        let client: PrinterPrincipal
        let expires: Date
    }
    typealias Probe = @Sendable (Config) async throws -> Void
    typealias Activation = @Sendable () -> Void
    typealias Prepare = @Sendable (Installation, PrinterRecord) async throws -> Activation

    let config: Config
    let keys: URL
    let server: String?
    let authority: SetupAuthority
    private let probe: Probe
    private let prepare: Prepare
    private var pending = [String: Pending]()
    private var adding = false
    private var attempts = [Date]()
    private var approvals = [Date]()

    init(config: Config, keys: URL, server: String?, paired: Bool = false, probe: @escaping Probe,
         prepare: @escaping Prepare = { _,_ in {} }) {
        self.config = config
        self.keys = keys
        self.server = server
        self.authority = SetupAuthority(root: config.dataDirectory, proxyOwner: paired ? nil : SetupAuthority.proxyKey(config.apiToken))
        self.probe = probe
        self.prepare = prepare
    }

    nonisolated func access(_ principal: PrinterPrincipal) -> Access {
        if authority.identity(principal) != nil { return principal.isPhone ? .owner : .approved }
        return principal.isBrowser ? .request : .operatorOnly
    }

    // A confirmation from an old tab cannot grant access to a different
    // signed-in browser or a different owner after a re-approval.
    nonisolated func session(_ client: PrinterPrincipal) -> String? {
        guard client.isBrowser else { return nil }
        let grant = authority.identity(client)
        return Pairing.digest([client.key, grant?.key ?? "", grant?.generation ?? ""].joined(separator: "/"))
    }

    func request(_ client: PrinterPrincipal, now: Date = .now) throws -> String {
        guard client.isBrowser, client.valid(), access(client) == .request else { throw SetupFailure.denied }
        pending = pending.filter { $0.value.expires > now && $0.value.client.key != client.key }
        guard pending.count < 32 else { throw SetupFailure.busy }
        var code: String
        repeat { code = String(Int.random(in: 10_000_000...99_999_999)) } while pending[code] != nil
        pending[code] = Pending(client: client, expires: now + 300)
        return code
    }

    func approve(_ code: String, by principal: PrinterPrincipal, now: Date = .now) throws {
        guard principal.isPhone, let owner = authority.identity(principal) else { throw SetupFailure.denied }
        approvals.removeAll { now.timeIntervalSince($0) >= 60 }
        guard approvals.count < 6 else { throw SetupFailure.busy }
        approvals.append(now)
        guard let entry = pending.removeValue(forKey: code), entry.expires > now,
              entry.client.valid(), access(entry.client) == .request else { throw SetupFailure.expired }
        try authority.allow(entry.client.key, owner: owner)
    }

    /// The catalog rename commits the transaction. After a crash, clean only
    /// the unpublished UUID reserved by this writer. The entrypoint also
    /// rebuilds camera sources from the committed catalog on every start.
    static func recover(_ layout: Installation, keys: URL) throws {
        let files = FileManager.default
        let journal = layout.root.appendingPathComponent(".pending-setup")
        guard files.fileExists(atPath: journal.path) else { return }
        let id = try String(contentsOf: journal, encoding: .utf8)
        guard PrinterRecord.validID(id) else { throw SetupFailure.storage }
        if !layout.manifest.printers.contains(where: { $0.id == id }) {
            for url in [keys.appendingPathComponent(id + ".code"), layout.directory(id)]
                where files.fileExists(atPath: url.path) {
                guard try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true
                else { throw SetupFailure.storage }
                try files.removeItem(at: url)
            }
        }
        try files.removeItem(at: journal)
    }

    func add(_ input: NewPrinter, by client: PrinterPrincipal, reviewed: String? = nil) async throws -> String {
        if let reviewed, reviewed != session(client) { throw SetupFailure.changed }
        guard let owner = authority.identity(client) else { throw SetupFailure.denied }
        let root = config.dataDirectory
        try input.validate(against: Installation.read(root), config: config, server: server)
        attempts.removeAll { Date.now.timeIntervalSince($0) >= 60 }
        guard !adding, attempts.count < 5 else { throw SetupFailure.busy }
        attempts.append(.now)
        adding = true
        defer { adding = false }

        // Only a read-only status probe is permitted before the commit. The
        // server-side broker destination and port are fixed by PrinterConnection.
        var candidate = config
        candidate.printerHost = input.host
        candidate.printerSerial = input.serial.uppercased()
        candidate.accessCode = input.code
        do { try await probe(candidate) } catch { throw SetupFailure.unreachable }
        try Task.checkCancellation()
        guard authority.identity(client) == owner else { throw SetupFailure.denied }
        // Share a short nonblocking lock with the CLI. Never hold it while
        // waiting for the printer, and always read the latest access list again.
        let lease: WriterLease
        do { lease = try WriterLease(root, name: ".printers.lock") } catch { throw SetupFailure.busy }
        defer { withExtendedLifetime(lease) {} }
        var catalog = try Installation.read(root)
        try Self.recover(Installation(root: root, manifest: catalog), keys: keys)
        try input.validate(against: catalog, config: config, server: server)
        var record = PrinterRecord(serialDigest: PrinterRecord.digest(candidate.printerSerial),
            name: input.name, host: input.host, serial: candidate.printerSerial, cameraMode: "on-demand")
        record.setupOwner = owner.key
        record.grants[owner.key] = .init(edit: false)
        catalog.printers.append(record)
        try catalog.validate(config)
        let layout = Installation(root: root, manifest: catalog)
        let directory = layout.directory(record.id)
        let key = keys.appendingPathComponent(record.id + ".code")
        let files = FileManager.default
        let bytes = try JSONEncoder().encode(catalog)
        let journal = root.appendingPathComponent(".pending-setup")
        guard bytes.count < 1_048_576, !files.fileExists(atPath: directory.path), !files.fileExists(atPath: key.path)
        else { throw SetupFailure.storage }
        try Data(record.id.utf8).write(to: journal, options: .atomic)
        var committed = false
        defer {
            if committed {
                try? files.removeItem(at: journal)
            } else if let current = try? Installation.read(root) {
                try? Self.recover(Installation(root: root, manifest: current), keys: keys)
            }
        }
        try files.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try record.binding.write(to: directory.appendingPathComponent(".identity"), options: .atomic)
        guard files.createFile(atPath: key.path, contents: Data(input.code.utf8), attributes: [.posixPermissions: 0o600])
        else { throw SetupFailure.storage }
        let activate = try await prepare(layout,record)
        try Task.checkCancellation()
        guard authority.identity(client) == owner else { throw SetupFailure.denied }
        // The private camera sidecar sees only generated aliases and LAN hosts.
        // Publish the list before the catalog. Never point a route at a missing key.
        let sources = keys.appendingPathComponent("sources")
        let previousSources = try? Data(contentsOf: sources)
        let aliases = catalog.printers.filter { $0.active && $0.id != catalog.legacyPrinterID }
            .compactMap { item in item.host.map { item.id + " " + $0 + "\n" } }.joined()
        try Data(aliases.utf8).write(to: sources, options: .atomic)
        do {
            try bytes.write(to: root.appendingPathComponent("printers.json"), options: .atomic)
        } catch {
            try? (previousSources ?? Data()).write(to: sources, options: .atomic)
            throw error
        }
        committed = true
        activate()
        return record.id
    }
}

extension PrinterSetupService {
    nonisolated func respond(to request: Request, action: String, client: PrinterPrincipal,
                             instance: String) async throws -> Response {
        guard request.headers[.contentType]?.lowercased() == "application/json",
              request.headers[.init("X-Clawprint-Setup")!]?.lowercased() == instance.lowercased(),
              UUID(uuidString: instance) != nil,
              !client.isBrowser || request.headers[.init("X-Clawprint-Setup-Session")!] == session(client),
              let bytes = try? await request.body.collect(upTo: 1024)
        else { return try error(.changed) }
        let data = Data(bytes.readableBytesView)
        do {
            switch action {
            case "request":
                return try json(["code": await self.request(client)])
            case "approve":
                struct Approval: Decodable { let code: String }
                let input = try JSONDecoder().decode(Approval.self, from: data)
                try await approve(input.code, by: client)
                return try json(["approved": true])
            case "add":
                let input = try JSONDecoder().decode(NewPrinter.self, from: data)
                let id = try await add(input, by: client, reviewed: request.headers[.init("X-Clawprint-Setup-Session")!])
                return try json(["id": id], status: .created)
            default: return Response(status: .notFound)
            }
        } catch let problem as SetupFailure { return try error(problem) }
        catch is DecodingError { return try error(.invalid) }
        catch { return try self.error(.storage) }
    }

    private nonisolated func error(_ failure: SetupFailure) throws -> Response {
        let status: HTTPResponse.Status = switch failure {
        case .denied: .forbidden
        case .expired, .changed, .duplicate, .limit: .conflict
        case .invalid: .badRequest
        case .busy: .tooManyRequests
        case .unreachable: .badGateway
        case .storage: .serviceUnavailable
        }
        return try json(ClawprintAPI.Problem(error: failure.message), status: status)
    }
}

import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// An exclusive lease for the server lifetime. Operator commands only change
/// configuration. They never run the migration or open a ledger for writing.
final class WriterLease: Sendable {
    let handle: FileHandle

    init(_ root: URL, name: String = ".clawprint.writer") throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent(name)
        let fd = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw Installation.Failure.storage }
        handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw Installation.Failure.busy }
    }
}

struct PrinterRecord: Codable, Equatable, Sendable {
    // Canonical lower-case UUIDs also serve as directory names. Never read an
    // arbitrary path or stream name from an HTTP request or the manifest.
    var id: String = UUID().uuidString.lowercased()
    var generation: String = UUID().uuidString.lowercased()
    var serialDigest: String
    var enabled = true
    var removed = false
    var name: String?
    var host: String?
    var serial: String?
    var controls = false
    var usage = false
    var cameraMode: String?
    var grants: [String: Grant] = [:]
    var setupOwner: String?
    var excludedBrowsers: Set<String>?

    struct Grant: Codable, Equatable, Sendable {
        var edit: Bool
        var nonce: String = UUID().uuidString.lowercased()
    }

    static func validID(_ id: String) -> Bool {
        UUID(uuidString: id)?.uuidString.lowercased() == id
    }

    static func digest(_ serial: String) -> String {
        Pairing.digest(serial.uppercased())
    }

    var active: Bool { enabled && !removed }
    var binding: Data { Data((id + "\n" + serialDigest + "\n").utf8) }
    var stream: String { "cp_" + id.replacingOccurrences(of: "-", with: "") }
}

struct PrinterManifest: Codable, Equatable, Sendable {
    var schema = 1
    var legacyPrinterID: String
    var printers: [PrinterRecord]

    func validate(_ config: Config) throws {
        guard schema == 1, printers.contains(where: { $0.id == legacyPrinterID }),
              printers.filter({ !$0.removed }).count <= 4 else { throw Installation.Failure.invalid }
        var ids = Set<String>(), serials = Set<String>(), hosts = Set<String>()
        for record in printers {
            guard PrinterRecord.validID(record.id), ids.insert(record.id).inserted,
                  PrinterRecord.validID(record.generation), Pairing.valid(record.serialDigest),
                  record.setupOwner.map(Pairing.valid) ?? true,
                  record.excludedBrowsers?.allSatisfy(Pairing.valid) ?? true,
                  record.grants.allSatisfy({ Pairing.valid($0.key) && PrinterRecord.validID($0.value.nonce) }),
                  !record.removed || (!record.enabled && record.grants.isEmpty),
                  record.cameraMode.map({ CameraMode(rawValue: $0) != nil }) ?? true
            else { throw Installation.Failure.invalid }
            if let name = record.name {
                guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      name.count <= 40, name.rangeOfCharacter(from: .controlCharacters) == nil
                else { throw Installation.Failure.invalid }
            }
            if record.removed { continue }
            let host: String
            if record.id == legacyPrinterID {
                guard record.serialDigest == PrinterRecord.digest(config.printerSerial),
                      record.host == nil, record.serial == nil, record.grants.isEmpty
                else { throw Installation.Failure.identity }
                host = config.printerHost
            } else {
                guard let h = record.host, let serial = record.serial, record.name != nil,
                      (1...253).contains(h.utf8.count), h.utf8.allSatisfy({ Self.alphanumeric($0) || $0 == 45 || $0 == 46 }),
                      !h.hasPrefix("."), !h.hasSuffix("."), !h.contains(".."),
                      (8...32).contains(serial.utf8.count), serial.utf8.allSatisfy(Self.alphanumeric),
                      record.serialDigest == PrinterRecord.digest(serial)
                else { throw Installation.Failure.invalid }
                host = h
            }
            guard hosts.insert(host.lowercased()).inserted, serials.insert(record.serialDigest).inserted
            else { throw Installation.Failure.duplicate }
        }
    }

    static func alphanumeric(_ c: UInt8) -> Bool {
        (48...57).contains(c) || (65...90).contains(c) || (97...122).contains(c)
    }
}

struct Installation: Sendable {
    enum Failure: Error { case identity, busy, duplicate, invalid, storage }
    enum Step { case staged, published }

    let root: URL
    let manifest: PrinterManifest

    func directory(_ id: String) -> URL {
        root.appendingPathComponent("printers", isDirectory: true).appendingPathComponent(id, isDirectory: true)
    }

    static func read(_ root: URL) throws -> PrinterManifest {
        let url = root.appendingPathComponent("printers.json")
        let data = try Data(contentsOf: url)
        guard data.count <= 1_048_576 else { throw Failure.invalid }
        return try JSONDecoder().decode(PrinterManifest.self, from: data)
    }

    static func checkDirectory(_ record: PrinterRecord, _ url: URL) throws {
        guard try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]).isDirectory == true,
              try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true,
              try Data(contentsOf: url.appendingPathComponent(".identity")) == record.binding
        else { throw Failure.identity }
    }

    /// Called under the writer lease before MQTT, the FTPS worker, video or
    /// notifications start. Existing invitation, pin and viewer files stay put.
    static func open(_ config: Config, checkpoint: (Step) throws -> Void = { _ in }) throws -> Installation {
        let root = config.dataDirectory, files = FileManager.default
        let catalog = root.appendingPathComponent("printers.json")
        let pending = root.appendingPathComponent(".printer-migration")
        let namespaces = root.appendingPathComponent("printers", isDirectory: true)
        try files.createDirectory(at: namespaces, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard try namespaces.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else { throw Failure.storage }
        if !files.fileExists(atPath: catalog.path) {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let children = try files.contentsOfDirectory(atPath: namespaces.path)
            let first: PrinterRecord
            if files.fileExists(atPath: pending.path) {
                first = try JSONDecoder().decode(PrinterRecord.self, from: Data(contentsOf: pending))
                guard children.allSatisfy({ $0 == first.id }) else { throw Failure.invalid }
            } else {
                // Missing manifest alongside existing namespaces is damage, not
                // a fresh installation. Never roll an active ledger back to v1.
                guard children.isEmpty else { throw Failure.invalid }
                first = PrinterRecord(serialDigest: PrinterRecord.digest(config.printerSerial))
                try encoder.encode(first).write(to: pending, options: .atomic)
            }
            let manifest = PrinterManifest(legacyPrinterID: first.id, printers: [first])
            try manifest.validate(config)
            let layout = Installation(root: root, manifest: manifest)
            let dest = layout.directory(first.id)
            if files.fileExists(atPath: dest.path) {
                // This exact private staging directory was never available to a
                // writer. The marker is removed before any worker can run.
                guard try dest.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else { throw Failure.storage }
                try files.removeItem(at: dest)
            }
            try files.createDirectory(at: dest, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            try first.binding.write(to: dest.appendingPathComponent(".identity"), options: .atomic)
            try copyLegacy(root, dest, first)
            try checkpoint(.staged)
            try encoder.encode(manifest).write(to: catalog, options: .atomic)
            try checkpoint(.published)
        }
        let manifest = try read(root)
        try manifest.validate(config)
        let layout = Installation(root: root, manifest: manifest)
        for record in manifest.printers where !record.removed || record.id == manifest.legacyPrinterID {
            try checkDirectory(record, layout.directory(record.id))
        }
        if files.fileExists(atPath: pending.path) { try files.removeItem(at: pending) }
        return layout
    }

    private static func copyLegacy(_ root: URL, _ dest: URL, _ first: PrinterRecord) throws {
        let files = FileManager.default
        for leaf in ["filament.json", "filament-seed.json", "request.json", "usage.json", "events.jsonl",
                     "state.json", "relay-state.json", "snapshots", "bridge"] {
            let original = root.appendingPathComponent(leaf)
            guard files.fileExists(atPath: original.path) else { continue }
            try copyChecked(original, dest.appendingPathComponent(leaf))
        }
        let ledger = dest.appendingPathComponent("filament.json")
        if files.fileExists(atPath: ledger.path) {
            var book = try JSONDecoder().decode(FilamentBook.self, from: Data(contentsOf: ledger))
            if var request = book.local?.request {
                // Only the migration can import an unscoped legacy receipt.
                // A late v1 worker writing the old path cannot affect this copy.
                guard request.ticket == nil else { throw Failure.identity }
                let usage = dest.appendingPathComponent("usage.json")
                let previous = request
                request.ticket = UsageTicket(printer: first.id, generation: first.generation)
                book.local?.request = request
                if var result = try? JSONDecoder().decode(UsageResult.self, from: Data(contentsOf: usage)),
                   result.request == previous {
                    result.request = request
                    try JSONEncoder().encode(result).write(to: usage, options: .atomic)
                }
                try JSONEncoder().encode(book).write(to: ledger, options: .atomic)
            }
        }
        // Init only reads existing state. It never registers or delivers.
        _ = try DeviceStore(directory: dest)
        try NotificationRelay.validateSavedState(in: dest)
    }

    private static func copyChecked(_ source: URL, _ dest: URL) throws {
        let files = FileManager.default
        let kind = try source.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey])
        guard kind.isSymbolicLink != true else { throw Failure.storage }
        if kind.isDirectory == true {
            try files.createDirectory(at: dest, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            for name in try files.contentsOfDirectory(atPath: source.path) {
                try copyChecked(source.appendingPathComponent(name), dest.appendingPathComponent(name))
            }
        } else {
            guard kind.isRegularFile == true else { throw Failure.storage }
            try files.copyItem(at: source, to: dest)
            guard files.contentsEqual(atPath: source.path, andPath: dest.path) else { throw Failure.storage }
        }
    }
}

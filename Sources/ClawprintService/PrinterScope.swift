import Foundation

/// A startup snapshot with live grant checks. Adding a target never changes
/// another request's destination. A policy change retires the old generation.
struct PrinterScope: Sendable {
    let root: URL
    let record: PrinterRecord
    let legacy: Bool
    var proxyOwner: String?

    var id: String { record.id }
    var prefix: String { "v2/printers/" + id }
    var stream: String { legacy ? "printer" : record.stream }

    func current() -> PrinterRecord? {
        guard record.active, let catalog = try? Installation.read(root), catalog.schema == 1,
              (catalog.legacyPrinterID == id) == legacy else { return nil }
        let matches = catalog.printers.filter { $0.id == id }
        guard matches.count == 1, var value = matches.first else { return nil }
        // The only mutable part of a live record is its access list.
        let grants = value.grants, excluded = value.excludedBrowsers
        value.excludedBrowsers = record.excludedBrowsers
        value.grants = record.grants
        guard value == record else { return nil }
        value.grants = grants
        value.excludedBrowsers = excluded
        return value
    }

    var active: Bool { current() != nil }

    // The relay sees only this one-way digest. Revoking and restoring access
    // creates a fresh consent boundary, even if the label and device are unchanged.
    func notificationScope(principal: String) -> String? {
        guard !legacy, let grant = current()?.grants[principal],
              PrinterRecord.validID(grant.nonce) else { return nil }
        return Pairing.digest(["clawprint/notifications/2", id, principal, grant.nonce].joined(separator: "/"))
    }

    func permit(_ principal: PrinterPrincipal) -> PrinterPermit? {
        guard let live = current(), principal.valid() else { return nil }
        let grant: PrinterRecord.Grant
        if legacy {
            grant = .init(edit: true, nonce: record.generation)
        } else if let saved = live.grants[principal.key], PrinterRecord.validID(saved.nonce) {
            grant = saved
        } else {
            // Only the owner's printers created via setup. A linked browser
            // inherits viewing alone, even if its separate login is an editor.
            guard principal.isBrowser, live.excludedBrowsers?.contains(principal.key) != true,
                  let key = live.setupOwner,
                  let link = SetupAuthority(root: root, proxyOwner: proxyOwner).identity(principal), link.key == key,
                  let saved = live.grants[key], PrinterRecord.validID(saved.nonce) else { return nil }
            grant = .init(edit: false, nonce: saved.nonce)
        }
        let key = Pairing.digest([id, record.generation, principal.key, grant.nonce].joined(separator: "/"))
        return PrinterPermit(scope: self, principal: principal, key: key, edit: grant.edit && principal.canEdit)
    }
}

/// Only a digest is used to name a grant. Re-creating an HA or camera user
/// with the same display name does not restore the old credential's grants.
struct PrinterPrincipal: Sendable {
    let key: String
    let canEdit: Bool
    let isPhone: Bool
    let isBrowser: Bool
    /// The same non-secret, abbreviated ID the owner sees in devices or viewers.
    /// Only local operator commands can grant access with it.
    let setupClient: String?
    let valid: @Sendable () -> Bool

    init(kind: String, credential: String, canEdit: Bool, valid: @escaping @Sendable () -> Bool = { true }) {
        let digest = Pairing.digest(credential)
        self.key = Pairing.digest(kind + "-" + digest)
        switch kind {
        case "device": setupClient = String(digest.prefix(12))
        case "web", "editor": setupClient = kind + "-" + digest.prefix(12)
        default: setupClient = nil
        }
        self.canEdit = canEdit
        self.isPhone = kind == "device" || kind == "proxy"
        self.isBrowser = kind == "web" || kind == "editor"
        self.valid = valid
    }
}

struct PrinterPermit: Sendable {
    let scope: PrinterScope
    let principal: PrinterPrincipal
    let key: String
    let edit: Bool

    func valid(write: Bool = false) -> Bool {
        guard let current = scope.permit(principal), current.key == key else { return false }
        return !write || (current.edit && edit)
    }

    /// Both clients must present the version they reviewed, even for identical
    /// jobs on identically named machines. A new grant cannot reuse an old plan.
    func target(version: UUID) -> String {
        Pairing.digest(key + "/" + version.uuidString)
    }
}

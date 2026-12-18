import Crypto
import Foundation

/// Web sessions and camera-only accounts never enter the phone pairing store.
/// A fresh lookup on every request makes removal effective for the next HLS segment.
public actor Viewers {
    public static let lifetime = 30 * 86400
    enum Role: String, Sendable {
        case viewer, editor
        var invitation: String { self == .editor ? "edit-invite-" : "invite-" }
        var session: String { self == .editor ? "editor-" : "web-" }
    }
    struct Ticket: Encodable {
        let id: UUID
        let prompt: EditorAction.Prompt
    }
    private struct Pending {
        let ticket: Ticket
        let action: EditorAction
        let created: Date
    }
    private var pending: [String:Pending] = [:]

    /// One 45-second confirmation per editor. Neither a preview nor a replay
    /// can execute a command, even after a role change or server restart.
    func preview(_ token: String, action: EditorAction, prompt: EditorAction.Prompt, at now: Date = .now) throws -> Ticket {
        guard role(token,at:now) == .editor else { throw InventoryConflict("Editor access expired.") }
        pending = pending.filter { (0..<45).contains(now.timeIntervalSince($0.value.created)) }
        let ticket = Ticket(id:UUID(),prompt:prompt)
        pending[Pairing.digest(token)] = Pending(ticket:ticket,action:action,created:now)
        return ticket
    }

    func take(_ token: String, id: UUID, at now: Date = .now) throws -> (EditorAction, EditorAction.Prompt) {
        let key = Pairing.digest(token)
        guard role(token,at:now) == .editor, let p = pending[key], p.ticket.id == id,
              (0..<45).contains(now.timeIntervalSince(p.created)) else {
            throw InventoryConflict("Confirmation expired. Check the current status and try again.")
        }
        pending[key] = nil
        return (p.action,p.ticket.prompt)
    }

    private let folder: URL
    nonisolated let instanceID: String

    public init(directory: URL) throws {
        folder = directory.appendingPathComponent("viewers", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        let identity = folder.appendingPathComponent(".instance")
        if !FileManager.default.fileExists(atPath:identity.path) {
            try Data(UUID().uuidString.lowercased().utf8).write(to:identity,options:.atomic)
        }
        let id = try String(contentsOf:identity,encoding:.utf8)
        guard UUID(uuidString:id) != nil else { throw InventoryConflict("Invalid server identity.") }
        instanceID = id
    }

    private func validUntil(_ file: URL, at now: Date, limit: Int) -> Bool {
        guard let text = try? String(contentsOf: file, encoding: .utf8),
              let end = Int(text) else { return false }
        let remaining = Double(end) - now.timeIntervalSince1970
        return remaining > 0 && remaining <= Double(limit)
    }

    /// The operator generates 12 random base-32 characters (60 bits) for one login.
    func redeem(_ input: String, role: Role = .viewer, at now: Date = .now) throws -> String? {
        guard input.utf8.count <= 32, input.utf8.allSatisfy({ $0 < 128 }) else { return nil }
        let code = input.uppercased().filter { $0 != "-" && $0 != " " }
        guard code.count == 12, code.allSatisfy({ "ABCDEFGHJKLMNPQRSTUVWXYZ23456789".contains($0) }) else { return nil }
        let invite = folder.appendingPathComponent(role.invitation + Pairing.digest(code))
        guard validUntil(invite, at: now, limit: 301) else { return nil }
        try FileManager.default.removeItem(at: invite)
        let token = SymmetricKey(size: .bits256).withUnsafeBytes { $0.map { String(format: "%02x", $0) }.joined() }
        let record = folder.appendingPathComponent(role.session + Pairing.digest(token))
        try Data(String(Int(now.timeIntervalSince1970) + Self.lifetime).utf8).write(to: record, options: .atomic)
        return token
    }

    func allowsWeb(_ token: String, at now: Date = .now) -> Bool {
        role(token,at:now) != nil
    }

    func role(_ token: String, at now: Date = .now) -> Role? {
        guard Pairing.valid(token) else { return nil }
        let digest = Pairing.digest(token)
        for role in [Role.viewer, .editor] {
            if validUntil(folder.appendingPathComponent(role.session + digest), at:now, limit:Self.lifetime) {
                return role
            }
        }
        return nil
    }

    func signOut(_ token: String) throws {
        guard Pairing.valid(token) else { return }
        let digest = Pairing.digest(token)
        pending[digest] = nil
        for role in [Role.viewer,.editor] {
            let file = folder.appendingPathComponent(role.session + digest)
            if FileManager.default.fileExists(atPath:file.path) { try FileManager.default.removeItem(at:file) }
        }
    }

    func allowsHomeAssistant(_ authorization: String) -> Bool {
        guard authorization.hasPrefix("Bearer ha."), authorization.utf8.count <= 107 else { return false }
        let parts = authorization.dropFirst(10).split(separator:".",omittingEmptySubsequences:false)
        guard parts.count == 2 else { return false }
        let name = String(parts[0]), secret = String(parts[1])
        guard (1...32).contains(name.utf8.count), name.first?.isLetter == true,
              name.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }),
              Pairing.valid(secret),
              let saved = try? String(contentsOf:folder.appendingPathComponent("ha-" + name),encoding:.utf8)
        else { return false }
        return constantTimeEqual(saved,Pairing.digest(secret))
    }

    func allowsVideo(_ authorization: String) -> Bool {
        allowsCamera(authorization) || allowsHomeAssistant(authorization)
    }

    func allowsCamera(_ authorization: String) -> Bool {
        guard authorization.utf8.count <= 160, authorization.prefix(6).lowercased() == "basic ",
              let raw = Data(base64Encoded: String(authorization.dropFirst(6))),
              let pair = String(data: raw, encoding: .ascii), let divider = pair.firstIndex(of: ":") else { return false }
        let name = String(pair[..<divider])
        let password = String(pair[pair.index(after: divider)...])
        guard (1...32).contains(name.utf8.count), name.first?.isLetter == true,
              name.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }),
              Pairing.valid(password),
              let saved = try? String(contentsOf: folder.appendingPathComponent("camera-" + name), encoding: .utf8)
        else { return false }
        return constantTimeEqual(saved, Pairing.digest(password))
    }
}

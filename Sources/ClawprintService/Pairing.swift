import Crypto
import Foundation

/// Only the operator on the Docker host can issue an invitation. Nothing useful
/// for logging in is stored on disk. Removal of one device also revokes its video.
public actor Pairing {
    private let directory: URL
    public init(directory: URL) throws {
        self.directory = directory.appendingPathComponent("pairing")
        try FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
    }

    nonisolated static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func valid(_ key: String) -> Bool {
        key.utf8.count == 64 && key.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    /// SHA256 of a fresh random invite is the filename. Removing it consumes
    /// the claim even if issuing the permanent token is interrupted.
    func redeem(_ invite: String, at now: Date = .now) throws -> String? {
        guard Self.valid(invite) else { return nil }
        let path = directory.appendingPathComponent("invite-" + Self.digest(invite))
        guard let stamp = try? String(contentsOf: path, encoding: .utf8),
              let expiry = TimeInterval(stamp), (0.0...301.0).contains(expiry-now.timeIntervalSince1970),
              expiry > now.timeIntervalSince1970 else { return nil }
        try FileManager.default.removeItem(at: path)
        let token = SymmetricKey(size: .bits256).withUnsafeBytes { bytes in
            bytes.map { String(format: "%02x", $0) }.joined()
        }
        let key = "device-" + Self.digest(token)
        let camera = Self.digest("clawprint-camera:" + token).prefix(32)
        let record = String(Int(now.timeIntervalSince1970)) + " " + Self.digest(String(camera))
        try Data(record.utf8).write(to: directory.appendingPathComponent(key), options: .atomic)
        return token
    }

    func revoke(_ token: String) throws {
        guard Self.valid(token) else { return }
        let path = directory.appendingPathComponent("device-" + Self.digest(token))
        if FileManager.default.fileExists(atPath: path.path) {
            try FileManager.default.removeItem(at: path)
        }
    }

    nonisolated func principal(_ token: String) -> PrinterPrincipal {
        let credential = directory.appendingPathComponent("device-" + Self.digest(token))
        return PrinterPrincipal(kind: "device", credential: token, canEdit: true) {
            FileManager.default.fileExists(atPath: credential.path)
        }
    }

    func allows(_ token: String) -> Bool {
        guard Self.valid(token) else { return false }
        return FileManager.default.fileExists(atPath: directory.appendingPathComponent("device-" + Self.digest(token)).path)
    }

    func allowsCamera(_ key: String) -> Bool {
        guard key.utf8.count == 32, key.allSatisfy(\.isHexDigit),
              let files = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return false }
        let hash = Self.digest(key)
        for file in files where file.hasPrefix("device-") {
            if let data = try? String(contentsOf: directory.appendingPathComponent(file), encoding: .utf8),
               let saved = data.split(separator: " ").last, constantTimeEqual(hash, String(saved)) { return true }
        }
        return false
    }
}

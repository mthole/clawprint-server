import Foundation
import Hummingbird
import NIOCore

/// A small display copy, never an imported file. Fixed-size sRGB pixels let
/// viewers render it without parsing someone else's image, metadata or URL.
struct DisplayPack: Codable, Equatable, Sendable {
    var name: String
    var welcome: String
    var adhesion: String
    var camera: String
    var finished: String
    var rgba: Data?
    var frames: [Int]?

    var valid: Bool {
        func safe(_ line: String, _ n: Int) -> Bool {
            line.utf8.count <= n * 12 && line.count <= n
                && line == line.trimmingCharacters(in: .whitespacesAndNewlines)
                && !line.unicodeScalars.contains {
                    $0.properties.isBidiControl || CharacterSet.controlCharacters.contains($0)
                        || CharacterSet.newlines.contains($0)
                }
        }
        guard safe(name, 32), !name.isEmpty, !name.hasPrefix("."),
              name.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\:")) == nil,
              safe(welcome, 80), safe(adhesion, 120), safe(camera, 52), safe(finished, 120),
              [welcome, adhesion, camera, finished].contains(where: { !$0.isEmpty }) else { return false }
        if let frames {
            return frames.count == 4 && frames.allSatisfy { (0...3).contains($0) } && rgba?.count == 384 * 384 * 4
        }
        return rgba == nil || rgba?.count == 192 * 192 * 4
    }
}

/// Owned by the printer runtime, independent of printer commands or telemetry.
/// Every write is conditional on the setup owner, grant, printer and revision
/// the phone actually reviewed. A browser approval alone never permits edits.
actor PrinterPersonality {
    struct Summary: Encodable, Sendable {
        let revision: UUID
        let name: String?
        let unavailable: Bool?
    }
    struct Document: Codable, Sendable {
        let id: String
        let revision: UUID
        let pack: DisplayPack?
        var target: String?
    }
    struct Change: Decodable {
        let quiet: Bool
        let pack: DisplayPack?
    }
    private let scope: PrinterScope
    private let file: URL
    private var current: Document?
    private let invalidRevision = UUID()
    static let limit = 1_048_576

    init(scope: PrinterScope) {
        self.scope = scope
        file = scope.root.appendingPathComponent("printers/" + scope.id + "/personality.json")
        // An invalid optional pack must not block monitoring or fall back to a
        // different machine's artwork. Don't silently overwrite a damaged file.
        if !FileManager.default.fileExists(atPath: file.path) {
            current = Document(id: scope.id, revision: UUID(), pack: nil)
        } else if let values = try? file.resourceValues(forKeys: [.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey]),
                  values.isRegularFile == true, values.isSymbolicLink != true, (values.fileSize ?? .max) <= Self.limit,
                  let bytes = try? Data(contentsOf: file),
                  let saved = try? JSONDecoder().decode(Document.self, from: bytes),
                  saved.id == scope.id, saved.target == nil, saved.pack?.valid != false {
            current = saved
        }
    }

    var summary: Summary {
        // An absent summary means an older server and allows local fallback.
        // Keep advertising support even if this printer’s record needs repair.
        guard let current else { return Summary(revision: invalidRevision, name: nil, unavailable: true) }
        return Summary(revision: current.revision, name: current.pack?.name, unavailable: nil)
    }

    private func ownerTarget(_ permit: PrinterPermit, revision: UUID) -> String? {
        guard permit.principal.isPhone,
              let owner = SetupAuthority(root: scope.root, proxyOwner: scope.proxyOwner).identity(permit.principal)
        else { return nil }
        return Pairing.digest(["personality", permit.key, owner.generation, revision.uuidString].joined(separator: "/"))
    }

    func view(_ permit: PrinterPermit) throws -> Document {
        guard permit.scope.id == scope.id, permit.scope.root == scope.root, permit.valid(),
              permit.principal.isPhone || permit.principal.isBrowser else { throw HTTPError(.notFound) }
        guard var value = current else { throw HTTPError(.serviceUnavailable) }
        value.target = ownerTarget(permit, revision: value.revision)
        return value
    }

    func update(_ pack: DisplayPack?, target: String, permit: PrinterPermit) throws -> Document {
        guard let expected = try view(permit).target else { throw HTTPError(.forbidden) }
        guard constantTimeEqual(expected, target) else { throw HTTPError(.conflict) }
        guard pack?.valid != false else { throw HTTPError(.badRequest) }
        let next = Document(id: scope.id, revision: UUID(), pack: pack)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let bytes = try encoder.encode(next)
        guard bytes.count <= Self.limit else { throw HTTPError(.badRequest) }
        try Installation.checkDirectory(scope.record, file.deletingLastPathComponent())
        guard try view(permit).target == expected else { throw HTTPError(.conflict) }
        try bytes.write(to: file, options: .atomic)
        current = next
        return try view(permit)
    }

    nonisolated static func response(_ doc: Document) throws -> Response {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return Response(status: .ok, headers: [.contentType: "application/json", .cacheControl: "no-store"],
                        body: .init(byteBuffer: ByteBuffer(bytes: try encoder.encode(doc))))
    }
}

extension HTTPAPI {
    func addPersonalityRoutes(_ path: RouterGroup<BasicRequestContext>) {
        guard let personality, let scope else { return }
        let api = self
        path.get("personality") { request, _ in
            guard api.isViewerTransport(request), let permit = scope.permit(api.phone(request)) else {
                return Response(status: .notFound)
            }
            return try await PrinterPersonality.response(personality.view(permit))
        }
        path.post("personality") { request, _ in
            guard api.isViewerTransport(request), request.headers[.origin] == nil,
                  request.headers[.contentType]?.lowercased() == "application/json",
                  let permit = scope.permit(api.phone(request)),
                  let expected = try await personality.view(permit).target else { return Response(status: .forbidden) }
            guard let target = request.headers[.init("X-Clawprint-Target")!],
                  constantTimeEqual(expected, target) else { return Response(status: .conflict) }
            guard let bytes = try? await request.body.collect(upTo: PrinterPersonality.limit),
                  let change = try? JSONDecoder().decode(PrinterPersonality.Change.self, from: Data(bytes.readableBytesView)),
                  change.quiet == (change.pack == nil) else { return Response(status: .badRequest) }
            return try await PrinterPersonality.response(personality.update(change.pack, target: target, permit: permit))
        }
    }
}

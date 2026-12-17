import Foundation
import Testing
@testable import ClawprintService

struct PairingTests {
    @Test func singleUseExpiryAndRevocation() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let auth = try Pairing(directory: dir)
        let invite = String(repeating: "bc", count: 32)
        let path = dir.appendingPathComponent("pairing/invite-" + Pairing.digest(invite))
        let now = Date(timeIntervalSince1970: 1000)
        try Data("999".utf8).write(to: path)
        #expect(try await auth.redeem(invite, at: now) == nil)
        try Data("1250".utf8).write(to: path)
        #expect(try await auth.redeem("../" + invite, at: now) == nil)
        let token = try #require(try await auth.redeem(invite, at: now))
        #expect(try await auth.redeem(invite, at: now) == nil)
        #expect(await auth.allows(token))
        #expect(await !auth.allows(invite))
        let camera = String(Pairing.digest("clawprint-camera:" + token).prefix(32))
        #expect(await auth.allowsCamera(camera))
        let file = dir.appendingPathComponent("pairing/device-" + Pairing.digest(token))
        let data = try String(contentsOf: file, encoding: .utf8)
        #expect(!data.contains(token) && !data.contains(camera))
        try await auth.revoke(token)
        #expect(await !auth.allows(token))
        #expect(await !auth.allowsCamera(camera))
    }
}

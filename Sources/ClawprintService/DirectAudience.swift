import BambuKit
import Foundation

/// The raw proof travels only in an authenticated request body. Keep just a
/// domain-separated digest and a monotonic request number on the server.
struct DirectClaim: Codable, Sendable {
    let proof: String
    let sequence: UInt64
    var valid: Bool { sequence > 0 && Pairing.valid(proof) }
    var key: String { Pairing.digest("direct-device/1/" + proof) }
}

struct DirectPreferences: Codable, Sendable {
    var sequence: UInt64
    var revoked: Bool
    var alertOptions: AlertOptions?
    var printers: [String: DirectFollow]?
}

struct DirectEnvelope: Decodable, Sendable {
    let token: String
    var claim: DirectClaim?
}

/// Personal topic overrides and explicit opt-in, stored once alongside each APNs registration.
struct DirectFollow: Codable, Equatable, Sendable {
    var id = UUID()
    var printer: String
    var enabled: Bool
    var options: AlertOptions?
}

/// A secondary printer never writes registration tokens to its own state file.
/// Channels are per follower, so unfollowing ends exactly one phone's activity.
struct DirectListener: Codable, Sendable {
    let scope: String
    let consent: UUID
    let environment: APNsEnvironment
    let channel: String
    let job: String
    let task: String?
    let started: Date
    var last: PrintActivityAttributes.ContentState

    func matches(_ device: Device, key: String) -> Bool {
        scope == key && environment == device.environment && device.printers?[key]?.id == consent
    }
}

/// A reverse proxy shares one bearer principal, but delivery remains a per-phone choice.
struct DirectAudience: Sendable {
    let binding: PrinterScope
    let principal: PrinterPrincipal
    let phones: DeviceStore
    var instance: String = ""
    var controls = true

    /// The iPhone can recompute this from its directory without exposing
    /// either UUID to Apple's delivery service.
    var eventTarget: String? {
        guard UUID(uuidString: instance) != nil else { return nil }
        return Pairing.digest("clawprint/action/2/" + instance.lowercased() + "." + binding.id.lowercased())
    }

    var key: String? {
        guard let permit = binding.permit(principal) else { return nil }
        return binding.legacy ? "original" : binding.notificationScope(principal: permit.principal.key)
    }

    func channel(_ digest: String?, for printer: PrinterSnapshot, in local: DeviceStore,
                 environment: APNsEnvironment) async -> String? {
        guard let digest, Pairing.valid(digest), let key,
              let phone = await phones.devices.first(where: { Pairing.digest($0.token) == digest })?.listening(to: key),
              environment == phone.environment, printer.isPrinting else { return nil }
        let state = await local.state
        guard self.key == key, state.changingChannels != true else { return nil }
        if binding.legacy { return state.channel(for: printer, environment: environment) }
        guard let entry = state.listeners?[digest], entry.matches(phone, key: key),
              printer.taskID != nil || printer.jobName != nil,
              state.planner.matchesRun(printer) else { return nil }
        // PREPARE can lack both fields. The persisted planner learns them on
        // the first identified report while the listener keeps its original channel.
        return entry.channel
    }
}

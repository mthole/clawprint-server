import BambuKit
import Foundation
import Hummingbird

/// Preferences apply only to the calling phone. A monitoring grant allows
/// subscribing to that printer, but never changes any physical settings.
struct PrinterNotificationRequest: Codable, Sendable {
    let scope: String
    var deviceToken: String?
    var enabled: Bool?
    var inherit: Bool?
    var options: AlertOptions?
}

struct PrinterNotificationState: Codable, Sendable {
    let scope: String
    let registered: Bool
    let enabled: Bool
    let inherited: Bool
    let options: AlertOptions
}

extension HTTPAPI {
    func addNotificationRoute(_ group: RouterGroup<BasicRequestContext>) {
        let api = self
        group.post("notifications") { request, _ in
            guard let input = try? ClawprintAPI.decoder.decode(PrinterNotificationRequest.self, from: await body(request)),
                  (input.inherit == nil || input.inherit == true && input.options == nil),
                  input.enabled == nil || (input.options == nil && input.inherit == nil)
            else { return Response(status: .badRequest) }
            guard let binding = api.scope, let permit = binding.permit(api.phone(request)), permit.valid()
            else { return Response(status: .notFound) }
            let scope = binding.legacy ? "original" : binding.notificationScope(principal: permit.principal.key)
            guard let scope, constantTimeEqual(input.scope, scope) else { return Response(status: .notFound) }
            do {
                let result: PrinterNotificationState
                if let relay = api.relay, api.pairing != nil {
                    let token = String((request.headers[.authorization] ?? "").dropFirst(7))
                    result = try await relay.preference(for: token, input: input)
                } else if let direct = api.direct, api.pairing == nil, api.pushesEnabled,
                          direct.key == scope, input.deviceToken != nil {
                    result = try await direct.phones.printerPreference(input, for: binding.id)
                } else { return Response(status: .notFound) }
                guard permit.valid() else { return Response(status: .notFound) }
                var response = try json(result)
                response.headers[.cacheControl] = "no-store"
                return response
            } catch RelayFailure.limited {
                return try json(ClawprintAPI.Problem(error: "Wait a moment and try again."),status: .tooManyRequests)
            } catch RelayFailure.refused, RelayFailure.disabled {
                return try json(ClawprintAPI.Problem(error: "Enable notifications on this iPhone before choosing printers."),status: .conflict)
            } catch {
                return try json(ClawprintAPI.Problem(error: "Couldn’t save this printer’s notification settings."),status: .serviceUnavailable)
            }
        }
    }
}

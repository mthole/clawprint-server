import Foundation

/// The service's settings, from the environment (the Docker compose file on the local host).
public struct Config: Sendable {
    public var printerHost: String
    public var printerSerial: String
    /// The printer's LAN access code, the MQTT password. Never logged.
    public var accessCode: String
    /// Where the service keeps events, pairings and filament inventory.
    public var dataDirectory: URL
    /// Shared token for existing HTTPS proxy installations. Pairing issues separate tokens.
    public var apiToken: String?
    /// go2rtc, for the camera. Nil runs without the camera.
    public var go2rtc: URL?
    public var port: Int = 8080
    /// APNs key; nil runs without pushes (events are still logged).
    public var apns: APNsCredentials?
    /// How often to ask for a whole report, in case a partial one was missed.
    public var pushAllEvery: Duration = .seconds(300)

    public init(printerHost: String, printerSerial: String, accessCode: String, dataDirectory: URL) {
        self.printerHost = printerHost
        self.printerSerial = printerSerial
        self.accessCode = accessCode
        self.dataDirectory = dataDirectory
    }

    public enum Error: Swift.Error, CustomStringConvertible {
        case missing(String)
        public var description: String {
            switch self {
            case .missing(let name): "\(name) is not set"
            }
        }
    }

    /// `PRINTER_HOST`, `PRINTER_SERIAL`, `PRINTER_ACCESS_CODE` (or `PRINTER_ACCESS_CODE_FILE`, for a
    /// Docker secret), and `CLAWPRINT_DATA` (default `./data`).
    public static func fromEnvironment(_ env: [String: String] = ProcessInfo.processInfo.environment) throws -> Config {
        func value(_ name: String) throws -> String {
            guard let v = env[name]?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty else { throw Error.missing(name) }
            return v
        }
        let root = URL(fileURLWithPath: env["CLAWPRINT_DATA"] ?? "data", isDirectory: true)
        let native = env["CLAWPRINT_PAIRING"] == "1" || env["CLAWPRINT_NATIVE"] == "1"
        let layout = native ? try? Installation.read(root) : nil
        let removed = layout?.printers.contains { $0.id == layout?.legacyPrinterID && $0.removed } == true
        let code: String
        if removed {
            // Retain the original API identity, never reconnect its retired hardware.
            code = ""
        } else if let file = env["PRINTER_ACCESS_CODE_FILE"] {
            code = try String(contentsOfFile: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
            if code.isEmpty { throw Error.missing("PRINTER_ACCESS_CODE_FILE contents") }
        } else {
            code = try value("PRINTER_ACCESS_CODE")
        }
        var config = Config(
            printerHost: try value("PRINTER_HOST"),
            printerSerial: try value("PRINTER_SERIAL"),
            accessCode: code,
            dataDirectory: root
        )
        config.apns = try apnsFromEnvironment(env)
        if let file = env["CLAWPRINT_API_TOKEN_FILE"] {
            config.apiToken = try String(contentsOfFile: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            config.apiToken = env["CLAWPRINT_API_TOKEN"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let token = config.apiToken, token.count < 32 { throw Error.missing("an API token of at least 32 characters") }
        config.go2rtc = env["GO2RTC_URL"].flatMap(URL.init(string:))
        config.port = env["PORT"].flatMap(Int.init) ?? 8080
        return config
    }

    /// `APNS_KEY_FILE` (or `APNS_KEY`, the PEM itself), `APNS_KEY_ID`, `APNS_TEAM_ID`, and
    /// `APNS_TOPIC`. Nil when no key is given.
    public static func apnsFromEnvironment(_ env: [String: String]) throws -> APNsCredentials? {
        let pem: String
        if let file = env["APNS_KEY_FILE"] {
            pem = try String(contentsOfFile: file, encoding: .utf8)
        } else if let key = env["APNS_KEY"], !key.isEmpty {
            pem = key
        } else {
            return nil
        }
        guard let keyID = env["APNS_KEY_ID"], !keyID.isEmpty else { throw Error.missing("APNS_KEY_ID") }
        guard let teamID = env["APNS_TEAM_ID"], !teamID.isEmpty else { throw Error.missing("APNS_TEAM_ID") }
        guard let topic = env["APNS_TOPIC"], !topic.isEmpty else { throw Error.missing("APNS_TOPIC") }
        return APNsCredentials(keyID: keyID, teamID: teamID, privateKeyPEM: pem,
                               topic: topic)
    }
}

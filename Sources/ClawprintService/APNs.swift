import AsyncHTTPClient
import Crypto
import Foundation
import NIOCore
import NIOHTTP1

/// Apple's push service, token-authenticated with the app's `.p8` key. Sends to device tokens
/// and to Live Activity broadcast channels, and manages channels.
public enum APNsEnvironment: String, Codable, Sendable, CaseIterable {
    case sandbox, production

    var pushHost: String { self == .sandbox ? "https://api.sandbox.push.apple.com" : "https://api.push.apple.com" }
    var channelHost: String {
        self == .sandbox ? "https://api-manage-broadcast.sandbox.push.apple.com:2195" : "https://api-manage-broadcast.push.apple.com:2196"
    }
}

public struct APNsCredentials: Sendable {
    public var keyID: String
    public var teamID: String
    /// The `.p8` file's contents (PEM).
    public var privateKeyPEM: String
    /// The app's bundle ID.
    public var topic: String

    public init(keyID: String, teamID: String, privateKeyPEM: String, topic: String) {
        self.keyID = keyID
        self.teamID = teamID
        self.privateKeyPEM = privateKeyPEM
        self.topic = topic
    }
}

/// One push, ready to send: headers plus a JSON payload.
public struct APNsRequest: Sendable, Equatable {
    public enum PushType: String, Sendable { case alert, liveactivity }
    public var pushType: PushType
    public var priority: Int
    public var collapseID: String?
    public var expiration: Date?
    public var payload: JSONObject

    public init(pushType: PushType, priority: Int, collapseID: String? = nil, expiration: Date? = nil, payload: JSONObject) {
        self.pushType = pushType
        self.priority = priority
        self.collapseID = collapseID
        self.expiration = expiration
        self.payload = payload
    }
}

/// A JSON payload, already encoded (so it is Sendable and Equatable).
public struct JSONObject: Sendable, Equatable {
    public var data: Data
    public init(_ data: Data) { self.data = data }
    /// For tests and logs.
    public var dictionary: [String: Any] {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }
}

public struct APNsError: Error, Equatable, CustomStringConvertible {
    public var status: Int
    public var reason: String
    public var description: String { "APNs \(status) \(reason)" }
    /// The token is dead: stop sending to it.
    public var tokenIsGone: Bool { status == 410 || ["BadDeviceToken", "Unregistered", "DeviceTokenNotForTopic"].contains(reason) }
    /// The broadcast channel is unusable: make a new one, or fall back to activity tokens.
    public var channelIsGone: Bool {
        ["ChannelNotRegistered", "BadChannelId", "BroadcastFeatureNotEnabled", "InvalidPushType"].contains(reason) || status == 410
    }
}

public actor APNsClient {
    private let credentials: APNsCredentials
    private let signer: P256.Signing.PrivateKey
    private let http: HTTPClient
    private var token: (value: String, madeAt: Date)?

    public init(credentials: APNsCredentials, http: HTTPClient = .shared) throws {
        self.credentials = credentials
        self.signer = try P256.Signing.PrivateKey(pemRepresentation: credentials.privateKeyPEM)
        self.http = http
    }

    /// To a device token (alerts, push-to-start, per-activity updates).
    public func send(_ push: APNsRequest, toDevice deviceToken: String, environment: APNsEnvironment) async throws {
        let topic = push.pushType == .liveactivity ? credentials.topic + ".push-type.liveactivity" : credentials.topic
        var request = HTTPClientRequest(url: "\(environment.pushHost)/3/device/\(deviceToken)")
        request.method = .POST
        request.headers.add(name: "apns-topic", value: topic)
        addCommonHeaders(&request, push)
        _ = try await perform(request, body: push.payload.data)
    }

    /// To everyone subscribed to a Live Activity broadcast channel.
    public func broadcast(_ push: APNsRequest, channelID: String, environment: APNsEnvironment) async throws {
        var request = HTTPClientRequest(url: "\(environment.pushHost)/4/broadcasts/apps/\(credentials.topic)")
        request.method = .POST
        request.headers.add(name: "apns-channel-id", value: channelID)
        addCommonHeaders(&request, push)
        _ = try await perform(request, body: push.payload.data)
    }

    /// Creates a broadcast channel that keeps the latest message for phones that were offline.
    public func createChannel(environment: APNsEnvironment) async throws -> String {
        var request = HTTPClientRequest(url: "\(environment.channelHost)/1/apps/\(credentials.topic)/channels")
        request.method = .POST
        let body = try JSONSerialization.data(withJSONObject: ["message-storage-policy": 1, "push-type": "LiveActivity"])
        let headers = try await perform(request, body: body)
        guard let id = headers.first(name: "apns-channel-id") else { throw APNsError(status: 0, reason: "NoChannelID") }
        return id
    }

    public func deleteChannel(_ id: String, environment: APNsEnvironment) async throws {
        var request = HTTPClientRequest(url: "\(environment.channelHost)/1/apps/\(credentials.topic)/channels")
        request.method = .DELETE
        request.headers.add(name: "apns-channel-id", value: id)
        _ = try await perform(request, body: Data())
    }

    private func addCommonHeaders(_ request: inout HTTPClientRequest, _ push: APNsRequest) {
        request.headers.add(name: "apns-push-type", value: push.pushType.rawValue)
        request.headers.add(name: "apns-priority", value: String(push.priority))
        if let id = push.collapseID { request.headers.add(name: "apns-collapse-id", value: String(decoding: Array(id.utf8.prefix(64)), as: UTF8.self)) }
        if let e = push.expiration { request.headers.add(name: "apns-expiration", value: String(Int(e.timeIntervalSince1970))) }
    }

    private func perform(_ request: HTTPClientRequest, body: Data) async throws -> HTTPHeaders {
        // Apple's limits: 4 KB for a device push, 5 KB for a Live Activity.
        guard body.count <= 4096 else { throw APNsError(status: 0, reason: "PayloadTooLarge") }
        var request = request
        request.headers.add(name: "authorization", value: "bearer \(try bearer())")
        request.headers.add(name: "content-type", value: "application/json")
        request.body = .bytes(ByteBuffer(bytes: body))
        let response = try await http.execute(request, timeout: .seconds(15))
        guard (200...204).contains(response.status.code) else {
            let data = try await response.body.collect(upTo: 16 * 1024)
            let reason = (try? JSONSerialization.jsonObject(with: Data(buffer: data)) as? [String: Any])?["reason"] as? String
            throw APNsError(status: Int(response.status.code), reason: reason ?? "Unknown")
        }
        return response.headers
    }

    /// The JWT, remade every 50 minutes (Apple refuses one over an hour old, and one remade
    /// more often than every 20 minutes).
    private func bearer(now: Date = Date()) throws -> String {
        if let token, now.timeIntervalSince(token.madeAt) < 50 * 60 { return token.value }
        let value = try Self.jwt(keyID: credentials.keyID, teamID: credentials.teamID, key: signer, issuedAt: now)
        token = (value, now)
        return value
    }

    static func jwt(keyID: String, teamID: String, key: P256.Signing.PrivateKey, issuedAt: Date) throws -> String {
        func b64(_ d: Data) -> String {
            d.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        let header = b64(Data(#"{"alg":"ES256","kid":"\#(keyID)"}"#.utf8))
        let claims = b64(Data(#"{"iss":"\#(teamID)","iat":\#(Int(issuedAt.timeIntervalSince1970))}"#.utf8))
        let signature = try key.signature(for: Data("\(header).\(claims)".utf8))
        return "\(header).\(claims).\(b64(signature.rawRepresentation))"
    }
}

private extension Data {
    init(buffer: ByteBuffer) { self.init(buffer.readableBytesView) }
}

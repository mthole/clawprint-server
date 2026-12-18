import BambuKit
import Foundation
import Hummingbird
import NIOCore

extension HTTPAPI {
    private static let cookieName = "__Host-clawprint"

    private static func webToken(_ request: Request) -> String {
        for part in (request.headers[.cookie] ?? "").split(separator: ";") {
            let value = part.trimmingCharacters(in: .whitespaces)
            if value.hasPrefix(cookieName + "=") {
                return String(value.dropFirst(cookieName.count + 1))
            }
        }
        return ""
    }

    private static func sameOrigin(_ request: Request) -> Bool {
        guard let host = request.head.authority, let origin = request.headers[.origin],
              origin.lowercased() == "https://" + host.lowercased(),
              request.headers[.contentType]?.lowercased() == "application/json" else { return false }
        return true
    }

    private static func sessionResponse(_ token: String?) -> Response {
        let age = token == nil ? 0 : Viewers.lifetime
        let cookie = "\(cookieName)=\(token ?? ""); Path=/; HttpOnly; Secure; SameSite=Strict; Max-Age=\(age)"
        return Response(status: .noContent, headers: [.setCookie: cookie, .cacheControl: "no-store"])
    }

    func addViewerRoutes(_ router: Router<BasicRequestContext>, viewers: Viewers) {
        let api = self
        // Only the small set of bundled files is addressable. No paths come from a request.
        if let webDirectory {
            let assets = [("index.html","text/html; charset=utf-8"),("monitor.css","text/css"),
                          ("monitor.js","text/javascript"),("editor.js","text/javascript"),("hls.light.min.js","text/javascript"),
                          ("apple-touch-icon.png","image/png"),("favicon.ico","image/vnd.microsoft.icon")]
            for (file, type) in assets {
                guard let data = try? Data(contentsOf: webDirectory.appendingPathComponent(file)) else { continue }
                let uri: RouterPath = file == "index.html" ? "/" : RouterPath("/" + file)
                router.get(uri) { _, _ in
                    var headers: HTTPFields = [
                        .contentType: type,
                        .cacheControl: "no-cache",
                        .contentSecurityPolicy: "default-src 'none'; script-src 'self'; connect-src 'self'; style-src 'self'; img-src 'self' blob:; media-src 'self' blob:; frame-ancestors 'none'; base-uri 'none'; form-action 'none'; object-src 'none'",
                    ]
                    headers[.init("Referrer-Policy")!] = "no-referrer"
                    headers[.init("X-Content-Type-Options")!] = "nosniff"
                    headers[.init("Cross-Origin-Resource-Policy")!] = "same-origin"
                    return Response(status: .ok, headers: headers, body: .init(byteBuffer: ByteBuffer(bytes: data)))
                }
            }
        }
        router.post("watch/login") { request, _ in
            guard api.isViewerTransport(request), Self.sameOrigin(request) else { return Response(status: .forbidden) }
            guard let bytes = try? await request.body.collect(upTo: 256),
                  let input = try? JSONDecoder().decode([String:String].self, from: Data(bytes.readableBytesView)),
                  let code = input["code"], let role = Viewers.Role(rawValue:input["role"] ?? "viewer"),
                  let token = try await viewers.redeem(code,role:role) else {
                return Response(status: .unauthorized, headers: [.cacheControl: "no-store"])
            }
            try await viewers.signOut(Self.webToken(request))
            return Self.sessionResponse(token)
        }
        router.post("watch/logout") { request, _ in
            guard api.isViewerTransport(request), Self.sameOrigin(request) else { return Response(status: .forbidden) }
            try await viewers.signOut(Self.webToken(request))
            return Self.sessionResponse(nil)
        }
        router.get("watch/status") { request, _ in
            guard api.isViewerTransport(request), let role = await viewers.role(Self.webToken(request)) else {
                return Response(status: .unauthorized, headers: [.cacheControl: "no-store"])
            }
            let status = await ViewerStatus(api,role:role)
            let data = try JSONEncoder().encode(status)
            return Response(status: .ok, headers: [.contentType: "application/json", .cacheControl: "no-store"],
                            body: .init(byteBuffer: ByteBuffer(bytes: data)))
        }
        router.post("watch/edit/:step") { request, context in
            let token = Self.webToken(request)
            guard api.isViewerTransport(request), Self.sameOrigin(request),
                  request.headers[.init("X-Clawprint-Editor")!] == "1",
                  await viewers.role(token) == .editor else { return Response(status:.forbidden) }
            guard let bytes = try? await request.body.collect(upTo:4096) else { return Response(status:.badRequest) }
            let data = Data(bytes.readableBytesView)
            do {
                switch try context.parameters.require("step") {
                case "prepare":
                    let action = try JSONDecoder().decode(EditorAction.self,from:data)
                    let plan = try await action.plan(api)
                    return try json(await viewers.preview(token,action:action,prompt:plan.prompt))
                case "confirm":
                    let input = try JSONDecoder().decode([String:UUID].self,from:data)
                    guard input.count == 1, let id = input["id"] else { return Response(status:.badRequest) }
                    let (action,prompt) = try await viewers.take(token,id:id)
                    let sent = try await api.applyEditor(action,checked:prompt)
                    return try json(["sent":sent],status:sent ? .accepted : .ok)
                case "alerts":
                    let change = try JSONDecoder().decode(ClawprintAPI.AlertChange.self,from:data)
                    try await api.monitor.setAlert(change)
                    return Response(status:.noContent)
                default: return Response(status:.notFound)
                }
            } catch is DecodingError {
                return try json(ClawprintAPI.Problem(error:"Check the values and try again."),status:.badRequest)
            } catch let error as PrinterCommand.ValidationError {
                return try json(ClawprintAPI.Problem(error:error.description),status:.badRequest)
            } catch let error as InventoryConflict {
                return try json(ClawprintAPI.Problem(error:error.description),status:.conflict)
            } catch {
                return try json(ClawprintAPI.Problem(error:"Couldn’t verify the change. Check the printer before trying again."),status:.serviceUnavailable)
            }
        }
        router.get("watch/camera/**") { request, context in
            guard api.isViewerTransport(request), await viewers.allowsWeb(Self.webToken(request)) else {
                return Response(status: .unauthorized)
            }
            return try await api.video(context.parameters.getCatchAll().joined(separator: "/"), query: request.uri.query)
        }
        router.get("ha/status") { request, _ in
            guard api.isViewerTransport(request) else { return Response(status:.forbidden) }
            guard await viewers.allowsHomeAssistant(request.headers[.authorization] ?? "") else {
                return Response(status:.unauthorized, headers:[.cacheControl:"no-store"])
            }
            let status = try await HomeStatus(api,instance:viewers.instanceID)
            let data = try JSONEncoder().encode(status)
            return Response(status:.ok,headers:[.contentType:"application/json",.cacheControl:"no-store"],
                            body:.init(byteBuffer:ByteBuffer(bytes:data)))
        }
        router.get("live/**") { request, context in
            guard api.isViewerTransport(request) else { return Response(status: .forbidden) }
            let credential = request.headers[.authorization] ?? ""
            guard await viewers.allowsVideo(credential) else {
                return Response(status: .unauthorized, headers: [.wwwAuthenticate: "Basic realm=\"Clawprint camera\"",
                                                                 .cacheControl: "no-store"])
            }
            let path = context.parameters.getCatchAll().joined(separator: "/")
            if path == "stream.ts", let live = api.camera?.video {
                let id: String
                let first: LiveVideo.Segment
                do { (id, first) = try await live.subscribe() }
                catch { return Response(status: .badGateway, headers: [.cacheControl: "no-store"]) }
                return Response(status: .ok, headers: [.contentType: "video/mp2t", .cacheControl: "no-store"],
                                body: .init { writer in
                    var part = first
                    while !Task.isCancelled {
                        guard await viewers.allowsVideo(credential) else { break }
                        try await writer.write(ByteBuffer(bytes: part.bytes))
                        guard let next = try? await live.next(id, after: part.number) else { break }
                        part = next
                    }
                    try await writer.finish(nil)
                })
            }
            return try await api.video(path, query: request.uri.query)
        }
    }

    private func isViewerTransport(_ request: Request) -> Bool {
        !behindProxy || request.headers[.init("X-Forwarded-Proto")!] == "https"
    }

    /// Phones, dashboards and external camera clients use the same named source.
    /// Reauthorize every request including each relative HLS resource.
    func video(_ rest: String, query: String?) async throws -> Response {
        guard let camera, let resource = VideoResource(rest, query: query) else { return Response(status: .notFound) }
        do {
            let data: Data
            let type: String
            switch resource {
            case .still:
                data = try await camera.frame()
                type = "image/jpeg"
            case .master:
                data = try await camera.video.master()
                type = "application/vnd.apple.mpegurl"
            case let .playlist(id):
                data = try await camera.video.playlist(id)
                type = "application/vnd.apple.mpegurl"
            case let .part(id, index):
                data = try await camera.video.segment(id, number: index)
                type = "video/mp2t"
            }
            return Response(status: .ok, headers: [.contentType: type, .cacheControl: "no-store"],
                            body: .init(byteBuffer: ByteBuffer(bytes: data)))
        } catch LiveVideo.Failure.missing {
            return Response(status: .notFound, headers: [.cacheControl: "no-store"])
        } catch {
            return Response(status: .badGateway, headers: [.cacheControl: "no-store"])
        }
    }
}

/// No incoming URL, query or session identifier is sent to go2rtc.
enum VideoResource: Equatable {
    case master, still, playlist(String), part(String, Int)

    init?(_ path: String, query: String?) {
        switch path {
        case "stream.m3u8": self = .master
        case "frame.jpeg": self = .still
        case "hls/playlist.m3u8", "hls/segment.ts":
            guard let query, query.utf8.count <= 72 else { return nil }
            let fields = query.split(separator: "&", omittingEmptySubsequences: false)
            guard let first = fields.first, first.hasPrefix("id=") else { return nil }
            let id = String(first.dropFirst(3))
            guard UUID(uuidString: id) != nil else { return nil }
            if path == "hls/playlist.m3u8" {
                guard fields.count == 1 else { return nil }
                self = .playlist(id)
            } else {
                guard fields.count == 2, fields[1].hasPrefix("n="),
                      let number = Int(fields[1].dropFirst(2)), number >= 0 else { return nil }
                self = .part(id, number)
            }
        default: return nil
        }
    }
}

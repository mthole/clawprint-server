import AsyncHTTPClient
import Foundation
import NIOCore
import Synchronization

/// A live camera may only serve the current, identified MQTT connection.
/// A new session cannot read the previous session's JPEG cache or HLS window.
final class CameraSession: Sendable {
    private let report = Mutex<(UUID, ContinuousClock.Instant)?>(nil)
    private let unmanaged: UUID?

    init(unmanaged: Bool = false) { self.unmanaged = unmanaged ? UUID() : nil }

    func verified() {
        report.withLock { previous in
            let now = ContinuousClock.now
            previous = (previous.flatMap { $0.1 > now ? $0.0 : nil } ?? UUID(), now + .seconds(35))
        }
    }
    func disconnect() { report.withLock { $0 = nil } }
    var id: UUID? {
        unmanaged ?? report.withLock { $0.flatMap { $0.1 > .now ? $0.0 : nil } }
    }
}

/// Server-wide preference. A missing or misspelled value never starts an idle camera.
public enum CameraMode: String, Sendable {
    case onDemand = "on-demand", printing, always

    public init(setting: String?) {
        self = setting.flatMap(CameraMode.init(rawValue:)) ?? .onDemand
    }

    public func shouldWarm(printing: Bool, reported: Date?, now: Date) -> Bool {
        switch self {
        case .always: return true
        case .onDemand: return false
        case .printing:
            guard printing, let reported else { return false }
            return (-5..<120).contains(now.timeIntervalSince(reported))
        }
    }
}

/// The printer's camera, through the go2rtc sidecar: go2rtc holds the one RTSPS connection to
/// the printer and fans it out (the printer stalls with three viewers of its own).
///
/// Keeps a still per event for 24 hours, for the alerts' pictures.
public actor Camera {
    public let go2rtc: URL
    public let stream: String
    nonisolated let video: LiveVideo
    private let directory: URL
    private let http: HTTPClient
    private let session: CameraSession
    private var decoding: (session: UUID, task: Task<Data, Error>)?
    private var cached: (session: UUID, frame: Data, at: ContinuousClock.Instant)?

    public init(go2rtc: URL, stream: String = "printer", dataDirectory: URL, http: HTTPClient = noRedirectClient, monitor: Monitor? = nil) throws {
        let session = monitor?.videoSession ?? CameraSession(unmanaged: true)
        self.session = session
        self.video = LiveVideo(base: go2rtc, stream: stream, http: http, session: session)
        self.go2rtc = go2rtc
        self.stream = stream
        self.directory = dataDirectory.appendingPathComponent("snapshots", isDirectory: true)
        self.http = http
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        Self.prune(directory)
    }

    /// Retain the existing segment producer. Never decode JPEGs to keep it alive.
    public func keepVideoWarm() async { await video.prewarm() }

    /// A current JPEG frame (about 2 s when the stream is cold), or an error after 6 s in all:
    /// an alert waits for it.
    public func frame() async throws -> Data {
        // One cold start and JPEG conversion even when a dashboard, a phone
        // and an event snapshot all arrive at the same time.
        guard let epoch = session.id else { throw LiveVideo.Failure.unavailable }
        if let cached, cached.session == epoch, cached.at.duration(to: .now) < .milliseconds(500) { return cached.frame }
        let task: Task<Data, Error>
        if let decoding, decoding.session == epoch {
            task = decoding.task
        } else {
            decoding?.task.cancel()
            task = Task { try await self.decodeFrame() }
            decoding = (epoch, task)
        }
        defer { if decoding?.session == epoch { decoding = nil } }
        let data = try await task.value
        guard session.id == epoch else { throw LiveVideo.Failure.unavailable }
        cached = (epoch, data, .now)
        return data
    }

    private func decodeFrame() async throws -> Data {
        let url = go2rtc.appendingPathComponent("api/frame.jpeg").absoluteString + "?src=\(stream)"
        let http = self.http
        return try await withThrowingTaskGroup(of: Data.self) { group in
            group.addTask {
                let response = try await http.execute(HTTPClientRequest(url: url), timeout: .seconds(6))
                guard response.status == .ok else { throw CameraError.status(Int(response.status.code)) }
                return Data(try await response.body.collect(upTo: 8 * 1024 * 1024).readableBytesView)
            }
            group.addTask {
                try await Task.sleep(for: .seconds(6))
                throw CameraError.timedOut
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    /// Grabs and keeps the frame for an event. Failures are logged by the caller, not fatal:
    /// the alert goes out without a picture.
    public func keepFrame(for eventID: String) async throws {
        guard Self.isSafeID(eventID) else { return }
        let data = try await frame()
        try data.write(to: directory.appendingPathComponent("\(eventID).jpg"), options: .atomic)
        Self.prune(directory)
    }

    /// A kept still, if it is under a day old.
    public func keptFrame(for eventID: String, now: Date = Date()) -> Data? {
        guard Self.isSafeID(eventID) else { return nil }
        let file = directory.appendingPathComponent("\(eventID).jpg")
        guard let modified = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
              now.timeIntervalSince(modified) <= 24 * 3600 else { return nil }
        return try? Data(contentsOf: file)
    }

    /// Deletes stills older than a day.
    static func prune(_ directory: URL, now: Date = Date()) {
        guard (try? directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false else { return }
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for file in files where file.pathExtension == "jpg" {
            guard (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? now
            if now.timeIntervalSince(modified) > 24 * 3600 { try? FileManager.default.removeItem(at: file) }
        }
    }

    /// Event ids are UUIDs; anything else could walk out of the directory.
    static func isSafeID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 64 && id.unicodeScalars.allSatisfy { "0123456789abcdefABCDEF-".unicodeScalars.contains($0) }
    }

    public enum CameraError: Error { case status(Int), timedOut }
}

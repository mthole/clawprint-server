import AsyncHTTPClient
import Foundation
import NIOCore

/// go2rtc's TS endpoint drains its buffer on every GET, even for the same sequence
/// number. Only this actor reads it. All authorized clients get immutable, replayable
/// HLS segments starting on the printer's keyframes. No video is written to disk.
actor LiveVideo {
    enum Failure: Error { case unavailable, malformed, missing }
    struct Segment: Sendable, Equatable {
        let number: Int
        let seconds: Double
        let bytes: Data
    }

    private let base: URL
    private let stream: String
    private let http: HTTPClient
    private let session: CameraSession
    private var source: UUID?
    private var epoch: String?

    func current(_ id: String) -> Bool {
        epoch == id && source != nil && source == session.id
    }
    private var codecs: String?
    private var accessed = ContinuousClock.now
    private var segments: [Segment] = []
    private var target = 1
    private var bytes = 0
    private var retryAt = ContinuousClock.now
    private var retrySeconds = 2

    init(base: URL, stream: String, http: HTTPClient, session: CameraSession = .init(unmanaged: true)) {
        self.session = session
        self.base = base
        self.stream = stream
        self.http = http
    }

    /// Periodic demand goes through the same epoch as browsers and apps.
    /// Back off unattended retries. Opening a viewer can always retry immediately.
    func prewarm() {
        guard epoch != nil || ContinuousClock.now >= retryAt else { return }
        startIfNeeded()
    }

    private func startIfNeeded() {
        accessed = .now
        guard let verified = session.id, epoch == nil || verified != source else { return }
        let id = UUID().uuidString
        source = verified
        epoch = id
        codecs = nil
        segments.removeAll()
        bytes = 0
        Task { await self.run(id) }
    }

    private func attach() async throws -> (String, String) {
        startIfNeeded()
        guard let id = epoch, current(id) else { throw Failure.unavailable }
        let start = ContinuousClock.now
        while codecs == nil, current(id), start.duration(to: .now) < .seconds(7) {
            try await Task.sleep(for: .milliseconds(60))
        }
        guard current(id), let codecs else { throw Failure.unavailable }
        return (id, codecs)
    }

    func master() async throws -> Data {
        let (id, codecs) = try await attach()
        return Data("""
        #EXTM3U
        #EXT-X-STREAM-INF:BANDWIDTH=6000000,CODECS="\(codecs)"
        hls/playlist.m3u8?id=\(id)

        """.utf8)
    }

    /// A single HTTP response works with decoders that don't pass the TLS
    /// configuration on to nested HLS requests. Never queue video per client.
    func subscribe() async throws -> (String, Segment) {
        let (id, _) = try await attach()
        let first = try await next(id, after: nil)
        return (id, first)
    }

    func next(_ id: String, after number: Int?) async throws -> Segment {
        let start = ContinuousClock.now
        while current(id), start.duration(to: .now) < .seconds(7) {
            accessed = .now
            if let number {
                // End a stalled reader instead of joining two nonadjacent GOPs.
                if let first = segments.first, first.number > number + 1 { throw Failure.missing }
                if let part = segments.first(where: { $0.number == number + 1 }) { return part }
            } else if let head = segments.last {
                return head
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw Failure.unavailable
    }

    func playlist(_ id: String) async throws -> Data {
        guard current(id) else { throw Failure.missing }
        accessed = .now
        let start = ContinuousClock.now
        while segments.isEmpty, current(id), start.duration(to: .now) < .seconds(7) {
            try await Task.sleep(for: .milliseconds(60))
        }
        guard current(id), !segments.isEmpty else { throw Failure.unavailable }
        let window = segments.suffix(6)
        var lines = ["#EXTM3U", "#EXT-X-VERSION:3", "#EXT-X-INDEPENDENT-SEGMENTS",
                     "#EXT-X-TARGETDURATION:\(target)", "#EXT-X-MEDIA-SEQUENCE:\(window.first!.number)"]
        for part in window {
            lines.append("#EXTINF:\(part.seconds),")
            lines.append("segment.ts?id=\(id)&n=\(part.number)")
        }
        return Data((lines.joined(separator: "\n") + "\n").utf8)
    }

    func segment(_ id: String, number: Int) throws -> Data {
        guard current(id), let part = segments.first(where: { $0.number == number }) else { throw Failure.missing }
        accessed = .now
        return part.bytes
    }

    private func read(_ relative: String, limit: Int) async throws -> Data {
        let url = base.appendingPathComponent("api").absoluteString + "/" + relative
        let response = try await http.execute(HTTPClientRequest(url: url), timeout: .seconds(5))
        guard response.status == .ok else { throw Failure.unavailable }
        return Data(try await response.body.collect(upTo: limit).readableBytesView)
    }

    private func run(_ id: String) async {
        defer { if epoch == id { finished() } }
        guard current(id) else { return }
        await receive(id)
    }

    private func finished() {
        if accessed.duration(to: .now) < .seconds(8) {
            retryAt = .now.advanced(by: .seconds(retrySeconds))
            retrySeconds = min(60, retrySeconds * 2)
        } else {
            retrySeconds = 2
            retryAt = .now
        }
        epoch = nil
        codecs = nil
        segments = []
        bytes = 0
    }

    private func receive(_ id: String) async {
        do {
            let master = try await read("stream.m3u8?src=" + stream, limit: 16384)
            let lines = String(decoding: master, as: UTF8.self).split(whereSeparator: \.isNewline)
            let prefix = "hls/playlist.m3u8?id="
            guard let url = lines.first(where: { $0.hasPrefix(prefix) }),
                  let info = lines.first(where: { $0.hasPrefix("#EXT-X-STREAM-INF:") }),
                  let codec = info.split(separator: "\"").first(where: { $0.hasPrefix("avc1.") }),
                  codec.count == 11, codec.dropFirst(5).allSatisfy(\.isHexDigit) else { return }
            let sid = url.dropFirst(prefix.count)
            guard (1...64).contains(sid.count), sid.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return }
            guard current(id) else { return }
            codecs = String(codec)
            var assembler = TransportSegments()
            var last = ContinuousClock.now
            // One short drain every 250 ms regardless of the number or speed of clients.
            // go2rtc releases the producer automatically when these reads stop.
            while current(id), accessed.duration(to: .now) < .seconds(8) {
                try await Task.sleep(for: .milliseconds(250))
                let data = try await read("hls/segment.ts?id=" + sid, limit: 6 * 1024 * 1024)
                guard current(id) else { return }
                for part in try assembler.append(data) {
                    if segments.isEmpty { target = max(1, Int(part.seconds.rounded())) }
                    guard part.seconds.rounded() <= Double(target) else { throw Failure.malformed }
                    last = .now
                    segments.append(part)
                    if segments.count >= 4 { retrySeconds = 2 }
                    bytes += part.bytes.count
                    // Six published plus eight previous segments for slow readers. The
                    // byte cap also bounds memory if the video bitrate changes abruptly.
                    while segments.count > 14 || bytes > 24 * 1024 * 1024 {
                        bytes -= segments.removeFirst().bytes.count
                    }
                }
                if last.duration(to: .now) > .seconds(7) { break }
            }
        } catch {
            // A fresh master request can start a new timeline. Never log a camera URI.
        }
    }
}

/// The pinned go2rtc MPEG-TS writer prefixes each drain with PAT and PMT packets,
/// followed by complete H.264 PES frames. Retain those two tables once per GOP.
/// Use the 90 kHz presentation clock so network jitter never changes playback speed.
struct TransportSegments {
    private var current = Data()
    private var start: Int?
    private var index = 0
    private static let packet = 188
    private static let limit = 6 * 1024 * 1024

    mutating func append(_ data: Data) throws -> [LiveVideo.Segment] {
        let size = Self.packet
        guard data.count >= 2 * size, data.count % size == 0 else { throw LiveVideo.Failure.malformed }
        var output: [LiveVideo.Segment] = []
        try data.withUnsafeBytes { raw in
            let b = raw.bindMemory(to: UInt8.self)
            guard b[0] == 0x47, b[size] == 0x47 else { throw LiveVideo.Failure.malformed }
            var from = size * 2
            for i in stride(from: from, to: b.count, by: size) {
                guard b[i] == 0x47 else { throw LiveVideo.Failure.malformed }
                guard let stamp = Self.keyframe(b, at: i) else { continue }
                if let start {
                    let ticks = (stamp - start) & 0xffff_ffff
                    guard (9000...360000).contains(ticks) else { throw LiveVideo.Failure.malformed }
                    try appendBytes(b, from..<i)
                    output.append(.init(number: index, seconds: Double(ticks) / 90000, bytes: current))
                    index += 1
                }
                current = Data(b.prefix(size * 2))
                start = stamp
                from = i
            }
            if start != nil { try appendBytes(b, from..<b.count) }
        }
        return output
    }

    private mutating func appendBytes(_ bytes: UnsafeBufferPointer<UInt8>, _ range: Range<Int>) throws {
        guard current.count + range.count <= Self.limit else { throw LiveVideo.Failure.malformed }
        current.append(contentsOf: bytes[range])
    }

    /// Accept H.264 access units that start with SPS or an IDR slice. The TS
    /// adaptation field, PES header and PTS must all fit inside this packet.
    private static func keyframe(_ bytes: UnsafeBufferPointer<UInt8>, at i: Int) -> Int? {
        guard bytes[i+1] & 0x40 != 0, bytes[i+3] & 0x10 != 0 else { return nil }
        let end = i + packet
        let p = i + 4 + (bytes[i+3] & 0x20 == 0 ? 0 : Int(bytes[i+4]) + 1)
        guard p + 14 <= end,
              bytes[p] == 0, bytes[p+1] == 0, bytes[p+2] == 1, bytes[p+3] == 0xe0,
              bytes[p+7] & 0x80 != 0, bytes[p+8] >= 5 else { return nil }
        let payload = p + 9 + Int(bytes[p+8])
        guard payload + 4 <= end else { return nil }
        for n in payload..<(end-3) where bytes[n] == 0 && bytes[n+1] == 0 && bytes[n+2] == 1 {
            let type = bytes[n+3] & 31
            if type == 1 { return nil }
            if type == 7 || type == 5 {
                let high = Int(bytes[p+9] & 14) << 29
                let mid = Int(bytes[p+10]) << 22 | Int(bytes[p+11] & 254) << 14
                return high | mid | Int(bytes[p+12]) << 7 | Int(bytes[p+13]) >> 1
            }
        }
        return nil
    }
}

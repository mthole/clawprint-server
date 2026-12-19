import Foundation
import NIOCore
import NIOPosix
import NIOSSL

/// Older Bambu cameras send discrete JPEGs over TLS rather than an H.264 feed.
/// Wire format documented at https://github.com/Doridian/OpenBambuAPI/blob/main/video.md
struct PrinterFrames: ByteToMessageDecoder {
    typealias InboundOut = Data
    static let limit = 8 * 1024 * 1024
    enum Failure: Error { case malformed, unavailable }

    static func usesJPEG(serial: String) -> Bool {
        // Choose a video transport, never decide whether a printer can be paired.
        switch serial.prefix(3).uppercased() {
        case "01P", "01S", "030", "039": true   // P1S, P1P, A1 mini, A1
        default: false
        }
    }

    static func login(code: String) throws -> ByteBuffer {
        guard (8...32).contains(code.utf8.count), code.utf8.allSatisfy(PrinterManifest.alphanumeric) else {
            throw Failure.unavailable
        }
        var payload = ByteBuffer()
        for word: UInt32 in [64, 0x3000, 0, 0] { payload.writeInteger(word, endianness: .little) }
        for field in ["bblp", code] {
            payload.writeString(field)
            payload.writeRepeatingByte(0, count: 32 - field.utf8.count)
        }
        return payload
    }

    static func frame(_ bytes: inout ByteBuffer) throws -> Data? {
        guard bytes.readableBytes >= 16,
              let count: UInt32 = bytes.getInteger(at: bytes.readerIndex, endianness: .little) else { return nil }
        let size = Int(count)
        guard (4...limit).contains(size) else { throw Failure.malformed }
        guard bytes.readableBytes >= 16 + size else { return nil }
        bytes.moveReaderIndex(forwardBy: 16)
        guard let picture = bytes.readSlice(length: size),
              picture.readableBytesView.starts(with: [0xff,0xd8]),
              picture.readableBytesView.suffix(2).elementsEqual([0xff,0xd9]) else { throw Failure.malformed }
        return Data(picture.readableBytesView)
    }

    func decode(context: ChannelHandlerContext, buffer: inout ByteBuffer) throws -> DecodingState {
        guard let frame = try Self.frame(&buffer) else { return .needMoreData }
        context.fireChannelRead(wrapInboundOut(frame))
        return .continue
    }
}

/// One reader per printer. Every consumer uses the same bounded in-memory frame.
/// A changed MQTT session, inactivity or a stalled camera retires the reader.
actor FrameCamera {
    private let host: String
    private let serial: String
    private let code: String
    private let session: CameraSession
    private var epoch: UUID?
    private var newest: (data: Data, at: ContinuousClock.Instant)?
    private var reader: Task<Void, Never>?
    /// Latch a normal idle close before awaiting socket cleanup. If demand
    /// returns in that window, the retiring reader hands off to a new one.
    struct Demand {
        private var deadline = ContinuousClock.now
        private var retryAt = ContinuousClock.now
        private var retiring = false

        mutating func request(at now: ContinuousClock.Instant = .now) {
            deadline = now + .seconds(10)
        }

        func wanted(at now: ContinuousClock.Instant = .now) -> Bool { now < deadline }
        func canStart(at now: ContinuousClock.Instant = .now) -> Bool {
            !retiring && wanted(at: now) && now >= retryAt
        }

        mutating func keepReading(at now: ContinuousClock.Instant = .now) -> Bool {
            if !wanted(at: now) { retiring = true }
            return !retiring
        }

        mutating func closed(at now: ContinuousClock.Instant = .now) -> Bool {
            let resume = retiring && wanted(at: now)
            retryAt = retiring || !wanted(at: now) ? now : now + .seconds(2)
            retiring = false
            return resume
        }
    }

    private var demand = Demand()

    init(host: String, serial: String, code: String, session: CameraSession) {
        self.host = host
        self.serial = serial
        self.code = code
        self.session = session
    }

    static func tlsContext() throws -> NIOSSLContext {
        guard let url = Bundle.module.url(forResource: "PrinterRoots", withExtension: "pem") else {
            throw PrinterFrames.Failure.unavailable
        }
        var config = TLSConfiguration.makeClientConfiguration()
        config.trustRoots = .certificates(try NIOSSLCertificate.fromPEMFile(url.path))
        config.certificateVerification = .fullVerification
        return try NIOSSLContext(configuration: config)
    }

    private func valid(_ id: UUID) -> Bool {
        session.id == id && epoch == id && demand.wanted()
    }

    private func shouldRead(_ id: UUID) -> Bool {
        session.id == id && epoch == id && demand.keepReading()
    }

    func warm() {
        guard let id = session.id else { return }
        if epoch != id {
            let old = reader
            old?.cancel()
            newest = nil
            epoch = id
            demand = Demand()
            demand.request()
            reader = Task {
                await old?.value
                await read(id)
            }
        } else {
            demand.request()
            if reader == nil && demand.canStart() { reader = Task { await read(id) } }
        }
    }

    func frame() async throws -> Data {
        guard let id = session.id else { throw PrinterFrames.Failure.unavailable }
        warm()
        let until = ContinuousClock.now + .seconds(6)
        while .now < until && valid(id) {
            if let newest, newest.at.duration(to: .now) < .seconds(4) { return newest.data }
            if reader == nil { break }
            try await Task.sleep(for: .milliseconds(60))
        }
        throw PrinterFrames.Failure.unavailable
    }

    private func read(_ id: UUID) async {
        defer {
            if epoch == id {
                reader = nil
                newest = nil
                if demand.closed(), session.id == id {
                    reader = Task { await read(id) }
                }
            }
        }
        guard !Task.isCancelled, shouldRead(id) else { return }
        do {
            let context = try Self.tlsContext(), name = serial
            let channel: NIOAsyncChannel<Data, ByteBuffer> = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                .connectTimeout(.seconds(4))
                .connect(host: host, port: 6000) { channel in
                    channel.eventLoop.makeCompletedFuture {
                        let pipeline = channel.pipeline.syncOperations
                        try pipeline.addHandler(NIOSSLClientHandler(context: context, serverHostname: name))
                        try pipeline.addHandler(ByteToMessageHandler(PrinterFrames()))
                        return try NIOAsyncChannel(wrappingChannelSynchronously: channel)
                    }
                }
            let start = ContinuousClock.now
            try await channel.executeThenClose { inbound, outbound in
                guard self.shouldRead(id), !Task.isCancelled else { return }
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask {
                        try await outbound.write(PrinterFrames.login(code: self.code))
                        for try await image in inbound {
                            guard !Task.isCancelled, await self.receive(image, id) else { return }
                        }
                    }
                    group.addTask {
                        while await self.active(id, since: start) { try await Task.sleep(for: .milliseconds(500)) }
                    }
                    defer {
                        group.cancelAll()
                        // Also release a writer waiting for the TLS handshake.
                        channel.channel.close(promise: nil)
                    }
                    try await group.next()
                }
            }
        } catch {
            // A failed camera never ends telemetry or includes an endpoint or code in logs.
        }
    }

    private func active(_ id: UUID, since start: ContinuousClock.Instant) -> Bool {
        shouldRead(id) && (newest?.at ?? start).duration(to: .now) < .seconds(8)
    }
    private func receive(_ data: Data, _ id: UUID) -> Bool {
        guard shouldRead(id) else { return false }
        newest = (data, .now)
        return true
    }
}

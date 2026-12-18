import Foundation
import Testing
@testable import ClawprintService

struct TransportTests {
    @Test func cameraWarmingIsOptInAndNeverTreatsStalePrintsAsRunning() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(CameraMode(setting: nil) == .onDemand)
        #expect(CameraMode(setting: "true") == .onDemand)
        #expect(CameraMode(setting: "always").shouldWarm(printing: false, reported: nil, now: now))
        #expect(!CameraMode.onDemand.shouldWarm(printing: true, reported: now, now: now))
        #expect(CameraMode.printing.shouldWarm(printing: true, reported: now-10, now: now))
        #expect(!CameraMode.printing.shouldWarm(printing: true, reported: now-120, now: now))
        #expect(!CameraMode.printing.shouldWarm(printing: false, reported: now, now: now))
        #expect(!CameraMode.printing.shouldWarm(printing: true, reported: now+120, now: now))
    }

    private let tables = Data(repeating: 0x47, count: 376)

    private func frame(_ pts: Int, nal: UInt8 = 0x65) -> Data {
        // One PES start with an access unit delimiter before the H.264 slice.
        let b = { (i: Int) in UInt8(truncatingIfNeeded: i) }
        var bytes: [UInt8] = [0x47,0x41,0,0x10, 0,0,1,0xe0, 0,0,0x80,0x80,5]
        bytes += [0x21 | b(pts >> 29) & 14, b(pts >> 22), b(pts >> 14) | 1,
                  b(pts >> 7), b(pts << 1) | 1]
        bytes += [0,0,0,1,9,0xf0,0,0,1,nal]
        return Data(bytes + [UInt8](repeating: 0, count: 188 - bytes.count))
    }

    @Test func segmentsSpanReadsWithoutDuplicatingTables() throws {
        var assembler = TransportSegments()
        let key = frame(90000, nal: 0x67)
        let diff = frame(96000, nal: 0x41)
        #expect(try assembler.append(tables + diff + key).isEmpty)
        #expect(try assembler.append(tables).isEmpty)
        let parts = try assembler.append(tables + diff + frame(180000) + frame(315000))
        #expect(parts == [
            .init(number: 0, seconds: 1, bytes: tables + key + diff),
            .init(number: 1, seconds: 1.5, bytes: tables + frame(180000))
        ])
    }

    @Test func wrapsSourceClockAndRejectsBadInput() throws {
        var assembler = TransportSegments()
        let nearEnd = frame(0x1_0000_0000 - 45000)
        let parts = try assembler.append(tables + nearEnd + frame(45000))
        #expect(parts.first?.seconds == 1)
        #expect(throws: LiveVideo.Failure.self) { try assembler.append(tables + frame(45000)) }
        #expect(throws: LiveVideo.Failure.self) { try assembler.append(tables.dropLast()) }
        #expect(throws: LiveVideo.Failure.self) { try assembler.append(tables + Data(repeating: 0, count: 188)) }
        var invalid = frame(90000)
        invalid[3] = 0x30
        invalid[4] = 255
        var next = TransportSegments()
        #expect(try next.append(tables + invalid + frame(180000)).isEmpty)
    }
}

import BambuKit
import Foundation
import Testing
@testable import ClawprintService

@Suite struct MonitorTests {
    func report(_ fields: [String: Any]) throws -> Data {
        var print: [String: Any] = ["command": "push_status", "msg": 0]
        print.merge(fields) { $1 }
        return try JSONSerialization.data(withJSONObject: ["print": print])
    }

    @Test func eventsReachTheSinkAndTheLog() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = try EventLog(directory: dir)
        let monitor = Monitor()
        let t0 = Date(timeIntervalSince1970: 1_797_440_000)
        // A partial report first (temperatures only) is not a baseline (review #11).
        await monitor.receive(try JSONSerialization.data(withJSONObject: ["print": ["command": "push_status", "msg": 1, "nozzle_temper": 30]]), at: t0 - 1)
        #expect(await monitor.snapshot == nil)
        await monitor.receive(try report(["gcode_state": "IDLE", "subtask_name": "Box"]), at: t0)
        await monitor.receive(try report(["gcode_state": "PREPARE", "subtask_name": "Box"]), at: t0 + 5)
        await monitor.receive(try report(["gcode_state": "RUNNING", "subtask_name": "Box", "layer_num": 1, "stg_cur": 0]), at: t0 + 200)
        await monitor.receive(try report(["msg": 1, "layer_num": 1]), at: t0 + 295)
        await monitor.receive(try report(["gcode_state": "RUNNING", "subtask_name": "Box", "stg_cur": 0, "layer_num": 2]), at: t0 + 300)
        await monitor.receive(Data("not json".utf8), at: t0 + 301) // ignored, not a crash
        await monitor.receive(try JSONSerialization.data(withJSONObject: ["print": ["command": "pause", "result": "success"]]), at: t0 + 302)
        #expect(await !monitor.report.firstLayerChecked)
        await monitor.receive(try report(["msg": 1, "layer_num": 2]), at: t0 + 315)
        #expect(await monitor.report.firstLayerChecked)
        #expect(await monitor.tick(now: t0 + 315 + 60).isEmpty)
        let offline = await monitor.tick(now: t0 + 315 + 121)
        #expect(offline.map(\.kind) == [.offlineMidPrint])

        await monitor.finish()
        var delivered: [PrinterEvent] = []
        for await e in monitor.events {
            delivered.append(e.event)
            try await log.append(e.event)
        }
        #expect(delivered.map(\.kind) == [.started, .firstLayerDone, .offlineMidPrint])
        #expect(try await log.all().map(\.kind) == [.started, .firstLayerDone, .offlineMidPrint])
        #expect(await monitor.snapshot?.jobName == "Box")
    }

    @Test func configFromEnvironment() throws {
        #expect(throws: Config.Error.self) { try Config.fromEnvironment([:]) }
        let c = try Config.fromEnvironment(["PRINTER_HOST": "h", "PRINTER_SERIAL": "s", "PRINTER_ACCESS_CODE": " c\n"])
        #expect(c.accessCode == "c")
        #expect(c.dataDirectory.lastPathComponent == "data")
    }
}

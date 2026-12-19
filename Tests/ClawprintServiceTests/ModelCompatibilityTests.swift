import BambuKit
import Foundation
import NIOCore
import Testing
@testable import ClawprintService

struct ModelCompatibilityTests {
    @Test func requireFreshBaselineForSingleNozzle() async throws {
        let m = Monitor()
        await m.disconnected()
        let partial = Data(#"{"print":{"command":"push_status","gcode_state":"RUNNING","nozzle_temper":225}}"#.utf8)
        await m.receive(partial, at: .now)
        #expect(await !m.ready)
        let complete = #"{"print":{"command":"push_status","gcode_state":"RUNNING","nozzle_temper":224.5,"bed_temper":51,"mc_percent":20}}"#
        let delta = complete.replacingOccurrences(of: #""print":{"#, with: #""print":{"msg":1,"#)
        await m.receive(Data(delta.utf8), at: .now)
        #expect(await !m.ready)
        await m.receive(Data(complete.utf8), at: .now)
        #expect(await m.ready)
        let first = await m.snapshot
        #expect(first?.activeExtruder?.temperature?.current == 224.5)
        #expect(first?.ams.isEmpty == true)
        await m.disconnected()
        await m.receive(partial, at: .now)
        #expect(await !m.ready)
    }

    @Test func idleProCanBeReviewedButOrdinaryAMSCannotBeHeated() async throws {
        let raw = #"{"print":{"command":"push_status","msg":0,"gcode_state":"FINISH","fun2":"00000020","ams":{"tray_exist_bits":"1","ams":[{"id":"0","info":"11001E03","dry_time":0,"dry_sf_reason":[],"dry_setting":{"dry_duration":-1,"dry_temperature":-1},"humidity_raw":25,"tray":[{"id":0,"tray_type":"PLA"}]}]}}}"#
        let (api,root) = try APITests().make(.init())
        defer { try? FileManager.default.removeItem(at:root) }
        await api.monitor.receive(Data(raw.utf8),at:.now)
        let p = try #require(await api.monitor.snapshot)
        let start = PrinterCommand.startDrying(ams:0,temperature:45,hours:4)
        #expect(p.ams.first?.drying == nil)
        #expect(HTTPAPI.refusal(for:start,printer:p,alertTask:nil) == nil)
        #expect(HTTPAPI.refusal(for:.startDrying(ams:0,temperature:85,hours:4),printer:p,alertTask:nil) != nil)
        let view = await ViewerStatus(api,role:.editor)
        #expect(view.printer?.units.first?.canDry == true)
        let v = await api.monitor.report.version
        let cmd = try EditorTests().action("startDrying",v,#","unit":0,"temperature":45,"hours":4"#)
        _ = try await cmd.plan(api)
        let lease = try await api.monitor.checkVersion(v,reserve:true)
        let ordinary = raw.replacingOccurrences(of:"11001E03",with:"11001E01")
        await api.monitor.receive(Data(ordinary.utf8),at:.now)
        #expect(!lease.current)
        let next = try #require(await api.monitor.snapshot)
        #expect(HTTPAPI.refusal(for:start,printer:next,alertTask:nil) != nil)
        await #expect(throws:InventoryConflict.self) { try await cmd.plan(api) }
    }

    @Test func noHeatOrLightWithoutMatchingHardware() async throws {
        let raw = Data(#"{"print":{"command":"push_status","msg":0,"nozzle_temper":199,"gcode_state":"RUNNING","ams":{"tray_exist_bits":"1","ams":[{"id":"0","humidity":"2","dry_time":0,"dry_setting":{"dry_duration":0,"dry_temperature":0},"tray":[{"id":0,"tray_type":"PLA"}]}]}}}"#.utf8)
        let (api,root) = try APITests().make(.init())
        defer { try? FileManager.default.removeItem(at:root) }
        await api.monitor.receive(raw,at:.now)
        let p = try #require(await api.monitor.snapshot)
        #expect(HTTPAPI.refusal(for:.chamberLight(on:true),printer:p,alertTask:nil) != nil)
        #expect(HTTPAPI.refusal(for:.startDrying(ams:0,temperature:45,hours:4),printer:p,alertTask:nil) != nil)
        let view = await ViewerStatus(api,role:.editor)
        #expect(view.printer?.units.first?.canDry == false)
        #expect(view.printer?.units.first?.humidity == nil)
        #expect(view.printer?.units.first?.humidityLevel == 2)
        let v = await api.monitor.report.version
        let cmd = try EditorTests().action("startDrying",v,#","unit":0,"temperature":45,"hours":4"#)
        await #expect(throws:InventoryConflict.self) { try await cmd.plan(api) }
    }
    @Test func selectCameraByTransportNotPairing() throws {
        for prefix in ["01P", "01s", "039", "030"] {
            #expect(PrinterFrames.usesJPEG(serial: prefix + "TESTPRINTER1"))
        }
        for prefix in ["00M", "094", "NEW"] {
            #expect(!PrinterFrames.usesJPEG(serial: prefix + "TESTPRINTER1"))
        }
        _ = try FrameCamera.tlsContext()
        let packet = try PrinterFrames.login(code: "abcdefgh")
        #expect(packet.readableBytes == 80)
        #expect(packet.getBytes(at: 0, length: 8) == [64,0,0,0,0,48,0,0])
        #expect(packet.getString(at: 16, length: 4) == "bblp")
        #expect(packet.getString(at: 48, length: 8) == "abcdefgh")
        #expect(throws: PrinterFrames.Failure.self) { try PrinterFrames.login(code: "short") }
        #expect(throws: PrinterFrames.Failure.self) { try PrinterFrames.login(code: String(repeating: "z", count: 33)) }
    }

    @Test func boundedCameraMessages() throws {
        let jpeg: [UInt8] = [0xff,0xd8,0x12,0x34,0xff,0xd9]
        var bytes = ByteBuffer()
        bytes.writeInteger(UInt32(jpeg.count), endianness:.little)
        bytes.writeRepeatingByte(0, count: 12)
        bytes.writeBytes(jpeg)
        let wire = Array(bytes.readableBytesView)
        for split in 0..<wire.count {
            var chunk = ByteBuffer(bytes: wire.prefix(split))
            #expect(try PrinterFrames.frame(&chunk) == nil)
            #expect(chunk.readerIndex == 0)
            chunk.writeBytes(wire.dropFirst(split))
            chunk.writeBytes(wire)
            #expect(try PrinterFrames.frame(&chunk) == Data(jpeg))
            #expect(try PrinterFrames.frame(&chunk) == Data(jpeg))
            #expect(chunk.readableBytes == 0)
        }
        for size in [0,3,PrinterFrames.limit + 1,Int(UInt32.max)] {
            var bad = ByteBuffer()
            bad.writeInteger(UInt32(size), endianness:.little)
            bad.writeRepeatingByte(0, count: 12)
            #expect(throws: PrinterFrames.Failure.self) { try PrinterFrames.frame(&bad) }
        }
        bytes.setInteger(UInt8(0), at: wire.count-1)
        #expect(throws: PrinterFrames.Failure.self) { try PrinterFrames.frame(&bytes) }
    }
    @Test func changingOnlyTheTrayDryingPresetRevokesTheCommand() async throws {
        let monitor = Monitor()
        let raw = #"{"print":{"command":"push_status","msg":0,"gcode_state":"IDLE","ams":{"tray_exist_bits":"1","ams":[{"id":0,"dry_time":0,"tray":[{"id":0,"tray_type":"PLA","drying_temp":55,"drying_time":8}]}]}}}"#
        for field in [#","drying_temp":55"#, #","drying_time":8"#] {
            await monitor.receive(Data(raw.utf8),at:.now)
            let version = await monitor.report.version
            let lease = try await monitor.checkVersion(version,reserve:false)
            #expect(lease.current)
            let changed = raw.replacingOccurrences(of:field,with:"")
            await monitor.receive(Data(changed.utf8),at:.now)
            #expect(!lease.current)
        }
    }

    @Test func losingDryerSupportInvalidatesAPendingCommand() async throws {
        let monitor = Monitor()
        let flat = #"{"print":{"command":"push_status","msg":0,"gcode_state":"IDLE","ams":{"tray_exist_bits":"1","ams":[{"id":0,"dry_time":0,"tray":[{"id":0,"tray_type":"PLA"}]}]}}}"#
        let heated = flat.replacingOccurrences(of: #""dry_time":0"#, with:
            #""dry_time":0,"dry_setting":{"dry_temperature":45,"dry_duration":4}"#)
        await monitor.receive(Data(heated.utf8), at: .now)
        let revision = await monitor.report.version
        let lease = try await monitor.checkVersion(revision, reserve:true)
        #expect(lease.current)
        await monitor.receive(Data(flat.utf8), at: .now)
        #expect(!lease.current)
        #expect(await monitor.snapshot?.ams.first?.supportsDrying == false)
    }
    @Test func viewerReturnsWhileFrameReaderCloses() {
        var demand = FrameCamera.Demand()
        let start = ContinuousClock.now
        demand.request(at: start)
        #expect(demand.canStart(at: start))
        let keptReading = demand.keepReading(at: start + .seconds(10))
        #expect(!keptReading)
        let reopen = start + .seconds(11)
        demand.request(at: reopen)
        #expect(!demand.canStart(at: reopen))
        let resumedEarly = demand.keepReading(at: reopen)
        #expect(!resumedEarly)
        let handedOff = demand.closed(at: reopen)
        #expect(handedOff)
        #expect(demand.canStart(at: reopen))
        let resumed = demand.keepReading(at: reopen)
        #expect(resumed)
        // An actual transport error must still back off.
        let retriedFailure = demand.closed(at: reopen)
        #expect(!retriedFailure)
        #expect(!demand.canStart(at: reopen + .seconds(1)))
        #expect(demand.canStart(at: reopen + .seconds(2)))
        let continuedWhileIdle = demand.keepReading(at: reopen + .seconds(10))
        #expect(!continuedWhileIdle)
        let restartedIdle = demand.closed(at: reopen + .seconds(10))
        #expect(!restartedIdle)
    }
}

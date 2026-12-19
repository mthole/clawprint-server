import BambuKit
import Foundation
import Logging
import Testing
@testable import ClawprintService

extension PushTests {
    private var rollover: TimeInterval { 7 * 3600 + 45 * 60 }

    private func longJob() throws -> PrinterSnapshot {
        var job = try snapshot(.running, layer: 870, percent: 85)
        job.jobName = "Box"
        job.taskID = "42"
        job.remainingMinutes = 90
        return job
    }

    private func startJob(_ sender: FakeSender, _ store: DeviceStore, _ coordinator: PushCoordinator) async throws {
        await sender.setChannelWorks()
        try await store.register(Device(token: "phone", environment: .sandbox, pushToStartToken: "start"))
        var started = event(.started)
        started.taskID = "42"
        await coordinator.handle(started, snapshot: try longJob(), now: t0)
    }

    private func restarted(_ sender: FakeSender, _ store: DeviceStore) async -> PushCoordinator {
        await PushCoordinator(sender: sender, store: store, planner: store.state.planner, logger: Logger(label: "restart"))
    }

    @Test func attentionSurvivesRolloverAndRecoveryNeedsNoMovement() async throws {
        let sender = FakeSender()
        let (c, store, dir) = try coordinator(sender)
        defer { try? FileManager.default.removeItem(at: dir) }
        try await startJob(sender, store, c)
        let purge = HMSEntry(attr: 0x1800_2000, code: 0x0003_0001)
        var job = try longJob()
        job.hms = [purge]
        let when = t0 + rollover
        await c.handle(event(.hmsWarning, detail: purge.text, code: purge.id), snapshot: job, now: when - 25)
        let early = try #require(await sender.sent.last)
        #expect(early.content["attention"] as? String == "purging")
        #expect((early.content["note"] as? String)?.contains("AMS HT") == true)
        #expect(early.content["endsAt"] == nil)
        #expect(early.request.priority == 10)
        let resumed = await restarted(sender, try DeviceStore(directory: dir))
        await resumed.progress(job, now: when)
        let starts = await sender.sent.filter { $0.event == "start" }
        #expect(starts.count == 2)
        #expect(starts.last?.content["attention"] as? String == "purging")
        #expect(starts.last?.content["note"] as? String == early.content["note"] as? String)
        job.gcodeState = .pause
        job.percent = 0
        job.layer = 0
        job.printError = PrintError(code: 0x1800_8011)
        await resumed.handle(event(.paused, detail: "Load a replacement spool.", code: "runout"),
                             snapshot: job, now: when + 1)
        let stopped = try #require(await sender.sent.last)
        #expect(stopped.target == "chan-sandbox-2")
        #expect(stopped.content["percent"] as? Int == 85 && stopped.content["layer"] as? Int == 870)
        #expect(stopped.content["attention"] as? String == "runout")
        let sent = await sender.sent.count
        await resumed.progress(job, now: when + 2)
        #expect(await sender.sent.count == sent)
        // Some devices return directly to RUNNING without a .resumed event.
        job.gcodeState = .running
        job.printError = nil
        job.hms = []
        await resumed.progress(job, now: when + 3)
        let clear = try #require(await sender.sent.last)
        #expect(clear.request.priority == 10)
        #expect(clear.content["phase"] as? String == "printing")
        #expect(clear.content["note"] == nil && clear.content["attention"] == nil)
        #expect(clear.content["endsAt"] != nil)
        #expect(clear.content["percent"] as? Int == 85)
    }

    @Test func lostUpdatesRetrySilentlyEvenWhenThePrinterStopsReporting() async throws {
        let sender = FakeSender()
        let (c, store, dir) = try coordinator(sender)
        defer { try? FileManager.default.removeItem(at: dir) }
        try await startJob(sender, store, c)
        let job = try longJob()
        await sender.failNextBroadcast()
        await c.handle(event(.offlineMidPrint), snapshot: job, now: t0 + 120)
        let before = await sender.sent.count
        await c.noReport(now: t0 + 125)
        #expect(await sender.sent.count == before)
        await sender.failNextBroadcast()
        await c.noReport(now: t0 + 130)
        await c.noReport(now: t0 + 141)
        #expect(await sender.sent.count == before) // backoff now 20s
        await c.noReport(now: t0 + 150)
        let delivered = await sender.sent
        #expect(delivered.count == before + 1)
        let offline = try #require(delivered.last)
        #expect(offline.kind == "broadcast" && offline.event == "update")
        #expect(offline.content["attention"] as? String == "offline")
        #expect(offline.aps["timestamp"] as? Int == Int((t0 + 120).timeIntervalSince1970))
        await c.noReport(now: t0 + 175)
        #expect(await sender.sent.count == delivered.count)
        await sender.failNextBroadcast()
        await c.progress(job, now: t0 + 180)
        #expect(await sender.sent.count == delivered.count)
        await c.progress(job, now: t0 + 190)
        let clear = try #require(await sender.sent.last)
        #expect(clear.kind == "broadcast" && clear.content["attention"] == nil)
        #expect(clear.content["endsAt"] != nil && clear.request.priority == 10)
        #expect(await sender.sent.count == delivered.count + 1)
    }

    @Test func finishAfterPrinterOutageEndsBothLiveActivities() async throws {
        let sender = FakeSender()
        let (coordinator, store, dir) = try coordinator(sender)
        defer { try? FileManager.default.removeItem(at: dir) }
        try await store.register(Device(token: "beta", environment: .production, pushToStartToken: "beta-start"))
        try await startJob(sender, store, coordinator)
        var job = try longJob()
        job.layer = 492
        job.totalLayers = 523
        job.percent = 96
        job.remainingMinutes = 11
        var events = EventEngine()
        _ = events.observe(job, at: t0 + 60)
        await coordinator.progress(job, now: t0 + 60)
        let channels = Set(await store.state.channels.values)
        try #require(channels.count == 2)

        // Reports stop before the last layer. An unavailable printer is not a finished job.
        let outage = try #require(events.tick(now: t0 + 181).first { $0.kind == .offlineMidPrint })
        await coordinator.handle(outage, snapshot: job, now: t0 + 181)
        let notices = await sender.sent.filter { $0.content["attention"] as? String == "offline" }
        #expect(Set(notices.map(\.target)) == channels)
        #expect(await sender.deleted.isEmpty)

        // The first fresh report after reconnection is already terminal.
        job.gcodeState = .finish
        job.layer = 523
        job.percent = 100
        job.remainingMinutes = 0
        let recovered = t0 + 20 * 60
        let finish = try #require(events.observe(job, at: recovered).first { $0.kind == .finished })
        await coordinator.handle(finish, snapshot: job, now: recovered)
        await coordinator.progress(job, now: recovered + 10)
        #expect(!events.observe(job, at: recovered + 10).contains { $0.kind == .finished })
        let ends = await sender.sent.filter { $0.event == "end" }
        #expect(ends.count == 2)
        #expect(Set(ends.map(\.target)) == channels)
        for end in ends {
            #expect(end.content["phase"] as? String == "finished")
            #expect(end.content["percent"] as? Int == 100)
            #expect(end.content["attention"] == nil)
        }
        #expect(Set(await sender.deleted) == channels)
        let persisted = try DeviceStore(directory: dir)
        #expect(await persisted.state.planner.active == nil)
        #expect(await persisted.state.channels.isEmpty)
    }

    @Test func onlyLatestAttentionCanRetryOnAnActiveChannel() async throws {
        let sender = FakeSender()
        let (c, store, dir) = try coordinator(sender)
        defer { try? FileManager.default.removeItem(at: dir) }
        try await startJob(sender, store, c)
        var stopped = try longJob()
        stopped.gcodeState = .pause
        stopped.stage = .init(id: 6)
        await sender.failNextBroadcast()
        await c.handle(event(.paused, code: "runout"), snapshot: stopped, now: t0 + 10)
        await c.progress(stopped, now: t0 + 21)
        let pause = try #require(await sender.sent.last)
        #expect(pause.content["attention"] as? String == "runout")
        await sender.failNextBroadcast()
        stopped.stage = .init(id: 35)
        await c.progress(stopped, now: t0 + 25)
        await c.progress(try longJob(), now: t0 + 26)
        let count = await sender.sent.count
        await c.progress(try longJob(), now: t0 + 65)
        #expect(await sender.sent.count == count)
        #expect(await sender.sent.last?.content["attention"] == nil)
        await sender.failNextBroadcast()
        await c.progress(stopped, now: t0 + 75)
        var done = try longJob()
        done.gcodeState = .finish
        await c.handle(event(.finished), snapshot: done, now: t0 + 76)
        let final = await sender.sent.count
        await c.noReport(now: t0 + 100)
        #expect(await sender.sent.count == final)
    }

    @Test func faultsReplaceOneAnotherBeforeProgressIsDue() throws {
        var plan = ActivityPlanner()
        var job = try longJob()
        _ = plan.handle(event(.started), snapshot: job, now: t0)
        job.printError = PrintError(code: 0x0300_800C)
        guard case .update(let first, 10) = plan.progress(job, now: t0 + 1).first
        else { Issue.record("Missing print_error without an event"); return }
        #expect(first.attention == .error && first.note?.contains("motion steps") == true)
        job.printError = .init(code: 0xDEAD_0001)
        guard case .update(let changed, 10) = plan.progress(job, now: t0 + 2).first
        else { Issue.record("Missing change of reason at the same phase"); return }
        #expect(changed.note?.contains("DEAD_0001") == true)
        job.printError = nil
        job.hms = [.init(attr: 0x0700_7000, code: 0x0002_0008)]
        #expect(plan.progress(job, now: t0 + 3).count == 1)
        #expect(plan.lastSent?.note?.contains("mapping table") == true)
        #expect(plan.handle(event(.hmsWarning, detail: "Late alert"), snapshot: job, now: t0 + 4).isEmpty)
        let old = PrinterEvent(kind: .offlineMidPrint, at: t0 + 4, taskID: "old")
        #expect(plan.handle(old, snapshot: job, now: t0 + 4).isEmpty)
        let lost = plan.handle(event(.offlineMidPrint), snapshot: job, now: t0 + 130)
        guard case .update(let silent, 10) = lost.first else { Issue.record("Missing offline"); return }
        #expect(silent.attention == .offline && silent.endsAt == nil)
        let saved = try JSONEncoder().encode(plan)
        var new = try JSONDecoder().decode(ActivityPlanner.self, from: saved)
        #expect(new.lastSent == silent)
        #expect(new.progress(job, now: t0 + 131).count == 1)
        #expect(new.lastSent?.attention == .error)
        job.hms = []
        #expect(new.progress(job, now: t0 + 132).count == 1)
        #expect(new.lastSent?.attention == nil && new.lastSent?.note == nil)
    }

    @Test(arguments: [0x0300_800C, 0x0300_400C])
    func retainedErrorDoesNotLeakThroughTheMonitor(code: Int) async throws {
        let m = Monitor()
        func report(_ phase: String, task: Int) -> Data {
            Data(#"{"print":{"command":"push_status","gcode_state":"\#(phase)","task_id":"\#(task)","print_error":\#(code)}}"#.utf8)
        }
        _ = await m.receive(report("FAILED", task: 1), at: t0)
        _ = await m.receive(report("PREPARE", task: 2), at: t0 + 1)
        let preparing = try #require(await m.snapshot)
        var planner = ActivityPlanner()
        _ = planner.handle(event(.started), snapshot: preparing, now: t0 + 1)
        _ = await m.receive(report("RUNNING", task: 2), at: t0 + 2)
        _ = await m.receive(report("FAILED", task: 2), at: t0 + 3)
        let settled = try #require(await m.tick(now: t0 + 14).first)
        let failed = try #require(await m.snapshot)
        let local = PrintActivityAttributes.ContentState(failed, now: t0 + 14)
        #expect(local.phase == .failed && local.note == nil)
        var restarted = planner
        _ = restarted.reconcile(failed, now: t0 + 14)
        _ = planner.handle(settled, snapshot: failed, now: t0 + 14)
        for last in [planner.lastEnd, restarted.lastEnd] {
            #expect(last?.content.phase == .failed && last?.content.note == nil)
        }
    }

    @Test func onlyTheCurrentJobCanKeepAShortageEstimate() async throws {
        let m = Monitor()
        let data = Data(#"{"print":{"command":"push_status","gcode_state":"RUNNING","task_id":"42","mc_percent":1,"layer_num":1}}"#.utf8)
        _ = await m.receive(data, at: t0)
        let job = try #require(await m.snapshot)
        let alert = PrinterEvent(kind: .filamentShortage, at: t0, jobName: job.jobName,
                                 detail: "AMS HT needs 370 g, about 151 g left.", taskID: job.taskID)
        await m.reportShortage(alert)
        let frame = PrintActivityAttributes.ContentState(try #require(await m.snapshot), now: t0)
        #expect(frame.attention == .lowFilament && frame.note == alert.detail)
        for second in stride(from: 10, through: 300, by: 10) {
            _ = await m.receive(data, at: t0 + Double(second))
        }
        let current = PrintActivityAttributes.ContentState(try #require(await m.snapshot), now: t0 + 300)
        #expect(current.attention == nil && current.note == nil)
        var newer = alert
        newer.at = t0 + 301
        await m.reportShortage(newer)
        let nextTask = Data(#"{"print":{"command":"push_status","gcode_state":"RUNNING","task_id":"43"}}"#.utf8)
        _ = await m.receive(nextTask, at: t0 + 302)
        #expect(await m.snapshot?.activityHints?.shortage == nil)
    }

    @Test func longPrintContinuesAcrossRestartsAndTwoEightHourWindows() async throws {
        let sender = FakeSender()
        let (first, initial, dir) = try coordinator(sender)
        defer { try? FileManager.default.removeItem(at: dir) }
        try await startJob(sender, initial, first)
        var job = try longJob()
        let handoff = t0 + rollover
        await first.progress(job, now: handoff - 10)
        #expect(await sender.channelsMade == 1)
        let store = try DeviceStore(directory: dir)
        let second = await restarted(sender, store)
        // No regular progress push is due, but the activity clock is independent.
        job.layer = 871
        await second.progress(job, now: handoff)
        let replacement = try #require(await store.state.channel(for: job, environment: .sandbox))
        #expect(replacement == "chan-sandbox-2")
        let messages = await sender.sent
        let starts = messages.filter { $0.event == "start" }
        try #require(starts.count == 2)
        let next = starts[1]
        #expect(next.target == "start")
        #expect(next.aps["input-push-channel"] as? String == replacement)
        #expect(next.aps["sound"] == nil)
        #expect((next.aps["alert"] as? [String: Any])?["title"] as? String == "Print continuing")
        #expect((next.aps["attributes"] as? [String: Any])?["jobName"] as? String == "Box")
        #expect(next.content["percent"] as? Int == 85)
        #expect(next.content["layer"] as? Int == 871)
        #expect(next.request.priority == 10)
        #expect(next.request.expiration == handoff + 120)
        let retired = try #require(messages.last)
        #expect(retired.target == "chan-sandbox-1")
        #expect(retired.event == "end")
        #expect(retired.content["phase"] as? String == "printing")
        #expect(try #require(retired.aps["dismissal-date"] as? Int) < Int(handoff.timeIntervalSince1970))
        #expect(await store.state.planner.activeTaskID == "42")
        #expect(await store.state.planner.lastEnd == nil)
        // Read back the saved channel and its independent lifetime after another restart.
        let loaded = try DeviceStore(directory: dir)
        let third = await restarted(sender, loaded)
        job.percent = 90
        await third.progress(job, now: handoff + 90)
        #expect(await sender.sent.last?.event == "update")
        #expect(await sender.sent.last?.target == replacement)
        await third.progress(job, now: handoff + rollover - 1)
        #expect(await sender.channelsMade == 2)
        try await loaded.register(Device(token: "phone", environment: .sandbox, pushToStartToken: "refreshed"))
        await third.progress(job, now: handoff + rollover)
        #expect(await sender.channelsMade == 3)
        #expect(await sender.sent.last(where: { $0.event == "start" })?.target == "refreshed")
        #expect(await sender.sent.filter { $0.request.pushType == .alert }.count == 1)
        job.gcodeState = .finish
        await third.handle(event(.finished), snapshot: job, now: handoff + rollover + 60)
        let end = try #require(await sender.sent.last)
        #expect(end.event == "end")
        #expect(end.target == "chan-sandbox-3")
        #expect(end.content["percent"] as? Int == 100)
        #expect(end.content["phase"] as? String == "finished")
        #expect(await loaded.state.planner.active == nil)
        await third.progress(try longJob(), now: handoff + rollover * 2)
        #expect(await sender.channelsMade == 3)
    }

    @Test func skipShortRemainderButRenewAPausedPrint() async throws {
        let sender = FakeSender()
        let (c, store, dir) = try coordinator(sender)
        defer { try? FileManager.default.removeItem(at: dir) }
        try await startJob(sender, store, c)
        var job = try longJob()
        job.remainingMinutes = 3
        await c.progress(job, now: t0 + rollover)
        #expect(await sender.channelsMade == 1)
        job.gcodeState = .pause
        await c.handle(event(.paused, detail: "Replace the spool"), snapshot: job, now: t0 + rollover + 1)
        await c.progress(job, now: t0 + rollover + 10)
        let next = try #require(await sender.sent.last { $0.event == "start" })
        #expect(next.content["phase"] as? String == "paused")
        #expect(next.content["note"] as? String == "Replace the spool")
        #expect(next.content["endsAt"] == nil)
        #expect(await sender.channelsMade == 2)
    }

    @Test func rejectedStartKeepsOldChannelUntilAReplacementIsAccepted() async throws {
        let sender = FakeSender()
        let (c, store, dir) = try coordinator(sender)
        defer { try? FileManager.default.removeItem(at: dir) }
        try await startJob(sender, store, c)
        let job = try longJob()
        await sender.kill("start")
        await c.progress(job, now: t0 + rollover)
        #expect(await store.state.channel(for: job, environment: .sandbox) == "chan-sandbox-1")
        #expect(await sender.sent.filter { $0.event == "end" }.map(\.target) == ["chan-sandbox-2"])
        #expect(await sender.deleted.isEmpty)
        #expect(await store.devices.first?.pushToStartToken == nil)
        try await store.register(Device(token: "phone", environment: .sandbox, pushToStartToken: "new-start"))
        await c.progress(job, now: t0 + rollover + 15)
        #expect(await sender.channelsMade == 2)
        await c.progress(job, now: t0 + rollover + 120)
        #expect(await store.state.channel(for: job, environment: .sandbox) == "chan-sandbox-3")
        #expect(await sender.sent.last { $0.event == "start" }?.target == "new-start")
    }
    @Test func progressForAnotherTaskCannotRenewOrUpdateThisPrint() async throws {
        let sender = FakeSender()
        let (c, store, dir) = try coordinator(sender)
        defer { try? FileManager.default.removeItem(at: dir) }
        try await startJob(sender, store, c)
        var job = try longJob()
        await c.progress(job, now: t0 + 10)
        job.taskID = "43"
        job.percent = 1
        await c.progress(job, now: t0 + rollover)
        #expect(await sender.channelsMade == 1)
        #expect(await sender.sent.filter { $0.kind == "broadcast" }.isEmpty)
        #expect(await store.state.planner.lastSent?.percent == 85)
    }

    @Test func noReplacementInAnotherEnvironmentWithoutAStartToken() async throws {
        let sender = FakeSender()
        let (c, store, dir) = try coordinator(sender)
        defer { try? FileManager.default.removeItem(at: dir) }
        try await store.register(Device(token: "tester", environment: .production))
        try await startJob(sender, store, c)
        let initial = await store.state.channels
        await c.progress(try longJob(), now: t0 + rollover)
        let live = await store.state.channels
        #expect(live[.sandbox] != initial[.sandbox])
        #expect(live[.production] == initial[.production])
        #expect(await sender.channelsMade == 3)
        let original = try #require(initial[.sandbox])
        #expect(await sender.sent.filter { $0.event == "end" }.map(\.target) == [original])
    }

    @Test func interruptedCleanupRetriesAfterRestartWithoutAnotherBanner() async throws {
        let sender = FakeSender()
        let (c, store, dir) = try coordinator(sender)
        defer { try? FileManager.default.removeItem(at: dir) }
        try await startJob(sender, store, c)
        let job = try longJob()
        let due = t0 + rollover
        await sender.setChannelUnavailable()
        await c.progress(job, now: due)
        await sender.setChannelWorks()
        await c.progress(job, now: due + 115)
        #expect(await sender.channelsMade == 1)
        await sender.failNextBroadcast()
        await c.progress(job, now: due + 120)
        #expect(await sender.channelsMade == 2)
        #expect(await sender.sent.filter { $0.event == "end" }.isEmpty)
        let reloaded = try DeviceStore(directory: dir)
        let recovered = await restarted(sender, reloaded)
        await recovered.progress(job, now: due + 140)
        #expect(await sender.sent.filter { $0.event == "end" }.map(\.target) == ["chan-sandbox-1"])
        #expect(await sender.sent.filter { $0.event == "start" }.count == 2)
        #expect(await sender.deleted.isEmpty)
        await recovered.progress(job, now: due + 3722)
        #expect(await sender.deleted == ["chan-sandbox-1"])
        #expect(await reloaded.state.channelEnds?.isEmpty == true)
    }

    @Test func finishWhileAppleAcceptsReplacementGoesToNewChannel() async throws {
        let sender = FakeSender()
        let (c, store, dir) = try coordinator(sender)
        defer { try? FileManager.default.removeItem(at: dir) }
        try await startJob(sender, store, c)
        let due = t0 + rollover, job = try longJob()
        await sender.holdNextStart()
        let handoff = Task { await c.progress(job, now: due) }
        for _ in 0..<1000 {
            if await sender.isWaiting { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        guard await sender.isWaiting else {
            await sender.releaseStart()
            Issue.record("Handoff did not reach APNs")
            return
        }
        #expect(await store.state.channel(for: job, environment: .sandbox) == "chan-sandbox-1")
        let interrupted = try DeviceStore(directory: dir)
        #expect(await interrupted.state.channels[.sandbox] == "chan-sandbox-1")
        #expect(await interrupted.state.channelEnds?.first?.id == "chan-sandbox-2")
        var finish = job
        finish.gcodeState = .finish
        let done = Task { await c.handle(event(.finished), snapshot: finish, now: due) }
        try await Task.sleep(for: .milliseconds(10))
        await sender.releaseStart()
        await handoff.value
        await done.value
        let messages = await sender.sent
        let end = try #require(messages.last)
        #expect(end.event == "end")
        #expect(end.target == "chan-sandbox-2")
        #expect(end.content["phase"] as? String == "finished")
        let start = try #require(messages.last { $0.event == "start" })
        let latest = try #require(end.aps["timestamp"] as? Int)
        #expect(try #require(start.aps["timestamp"] as? Int) < latest)
        #expect(await store.state.planner.lastEnd?.content.percent == 100)
    }


    @Test func missingProgressDoesNotResetTheNewCard() async throws {
        let sender = FakeSender()
        let (c, store, dir) = try coordinator(sender)
        defer { try? FileManager.default.removeItem(at: dir) }
        try await startJob(sender, store, c)
        var job = try longJob()
        job.percent = nil
        job.remainingMinutes = nil
        await c.progress(job, now: t0 + rollover)
        let latest = try #require(await sender.sent.last { $0.event == "start" })
        #expect(latest.content["percent"] as? Int == 85)
        #expect(await store.state.planner.lastSent?.percent == 85)
        let metadata = try #require(latest.aps["attributes"] as? [String: Any])
        #expect(metadata["channelKey"] as? String == "d7b4a91902878278e242cdd4")
        #expect(metadata["taskID"] as? String == "42")
        #expect(!metadata.values.contains { $0 as? String == "chan-sandbox-2" })
    }

    @Test func lostEndRetriesTheCorrectResultAcrossRestart() async throws {
        let sender = FakeSender()
        let (c, store, dir) = try coordinator(sender)
        defer { try? FileManager.default.removeItem(at: dir) }
        try await startJob(sender, store, c)
        var job = try longJob()
        let due = t0 + rollover
        await c.progress(job, now: due)
        job.gcodeState = .finish
        await sender.failNextBroadcast()
        await c.handle(event(.finished), snapshot: job, now: due + 90)
        let restored = try DeviceStore(directory: dir)
        #expect(await restored.state.planner.active == nil)
        let recovered = await restarted(sender, restored)
        await recovered.progress(job, now: due + 110)
        await recovered.progress(job, now: due + 130)
        let messages = await sender.sent
        let results = messages.filter { $0.event == "end" && $0.target == "chan-sandbox-2" }
        try #require(results.count == 1)
        #expect(results[0].content["phase"] as? String == "finished")
        #expect(results[0].content["percent"] as? Int == 100)
        #expect(results[0].aps["dismissal-date"] as? Int == Int((due + 90 + 1800).timeIntervalSince1970))
        #expect(messages.filter { $0.request.pushType == .alert }.count == 2)
        #expect(await restored.state.channelEnds?.contains { $0.content != nil } == false)
    }

    @Test func crashBeforeCommitEndsOnlyTheUncertainCandidate() async throws {
        let sender = FakeSender()
        let (c, store, dir) = try coordinator(sender)
        defer { try? FileManager.default.removeItem(at: dir) }
        try await startJob(sender, store, c)
        var job = try longJob()
        let due = t0 + rollover
        try await store.stageReplacement("provisional", for: .sandbox, at: due, content: .init(job, now: due))
        let restored = try DeviceStore(directory: dir)
        let recovered = await restarted(sender, restored)
        job.remainingMinutes = 2
        await recovered.progress(job, now: due + 10)
        #expect(await restored.state.channel(for: job, environment: .sandbox) == "chan-sandbox-1")
        #expect(await sender.sent.filter { $0.event == "end" }.map(\.target) == ["provisional"])
        #expect(await sender.channelsMade == 1)
    }

    @Test(arguments: [PrinterEvent.Kind.canceled, .failed])
    func unsuccessfulFinishAfterHandoff(_ kind: PrinterEvent.Kind) async throws {
        let sender = FakeSender()
        let (c, store, dir) = try coordinator(sender)
        defer { try? FileManager.default.removeItem(at: dir) }
        try await startJob(sender, store, c)
        var job = try longJob()
        let due = t0 + rollover
        await c.progress(job, now: due)
        job.gcodeState = .failed
        await c.handle(event(kind), snapshot: job, now: due + 120)
        let last = try #require(await sender.sent.last)
        #expect(last.target == "chan-sandbox-2")
        #expect(last.content["phase"] as? String == kind.rawValue)
        #expect(last.content["percent"] as? Int == 85)
        #expect(await store.state.channel(for: job, environment: .sandbox) == nil)
    }


    @Test(arguments: [true, false])
    func lateIdentityAfterPreparation(firstTick: Bool) async throws {
        let sender = FakeSender()
        await sender.setChannelWorks()
        let (c, store, dir) = try coordinator(sender)
        defer { try? FileManager.default.removeItem(at: dir) }
        try await store.register(.init(token: "phone", environment: .sandbox, pushToStartToken: "start"))
        if !firstTick { await c.progress(try snapshot(.idle), now: t0 - 1) }
        var preparing = try snapshot(.prepare, layer: 0, percent: 0)
        preparing.taskID = nil
        preparing.jobName = nil
        await c.handle(.init(kind: .started, at: t0), snapshot: preparing, now: t0)
        let job = try longJob()
        await c.progress(job, now: t0 + 20)
        let saved = try DeviceStore(directory: dir)
        #expect(await saved.state.planner.activeTaskID == "42")
        #expect(await saved.state.planner.active?.jobName == "Box")
        #expect(await saved.state.channel(for: job, environment: .sandbox) == "chan-sandbox-1")
        let restarted = await restarted(sender, saved)
        await restarted.progress(job, now: t0 + rollover)
        #expect(await sender.channelsMade == 2)
        #expect(await sender.sent.filter { $0.request.pushType == .alert }.count == 1)
    }

    @Test func interruptedFirstStartDoesNotUpdatePriorPrint() async throws {
        let sender = FakeSender()
        await sender.setChannelWorks()
        let (c, store, dir) = try coordinator(sender)
        defer { try? FileManager.default.removeItem(at: dir) }
        try await startJob(sender, store, c)
        var planner = await store.state.planner
        var newJob = try longJob()
        newJob.percent = 2
        newJob.jobName = "Other"
        newJob.taskID = "43"
        _ = planner.handle(.init(kind: .started, at: t0 + 90, jobName: "Other", taskID: "43"),
                           snapshot: newJob, now: t0 + 90)
        try await store.setPlanner(planner, starting: true)
        let saved = try DeviceStore(directory: dir)
        let resumed = await restarted(sender, saved)
        await resumed.progress(newJob, now: t0 + 180)
        await resumed.progress(newJob, now: t0 + 190)
        #expect(await saved.state.channel(for: newJob, environment: .sandbox) == "chan-sandbox-2")
        // The multi-printer store can persist the previous job's last frame.
        // Only dismiss that frame, never broadcast the new job to its predecessor.
        let prior = await sender.sent.filter { $0.target == "chan-sandbox-1" }
        try #require(prior.count == 1)
        #expect(prior[0].event == "end")
        #expect(prior[0].content["percent"] as? Int == 85)
        #expect(prior[0].aps["dismissal-date"] as? Int == Int((t0 + 180).timeIntervalSince1970))
        #expect(await sender.sent.filter { $0.request.pushType == .alert }.count == 1)
        #expect(await sender.deleted == ["chan-sandbox-1"])
    }

    @Test func secondaryHandoffWaitsForAcceptanceAndNeverUsesTheOriginalChannel() async throws {
        let sender = FakeSender()
        let (_, phones, root) = try coordinator(sender)
        defer { try? FileManager.default.removeItem(at: root) }
        let a = PrinterRecord(serialDigest: PrinterRecord.digest("EXAMPLEH2C00001"))
        var b = PrinterRecord(serialDigest: PrinterRecord.digest("EXAMPLEH2C00002"))
        let user = PrinterPrincipal(kind: "proxy", credential: "test-bearer", canEdit: true)
        b.grants[user.key] = .init(edit: false)
        let list = PrinterManifest(legacyPrinterID: a.id, printers: [a,b])
        try JSONEncoder().encode(list).write(to: root.appendingPathComponent("printers.json"))
        let peer = DirectAudience(binding: .init(root: root, record: b, legacy: false), principal: user, phones: phones)
        let scope = try #require(peer.key)
        let folder = root.appendingPathComponent(b.id)
        let second = try DeviceStore(directory: folder)
        let relay = PushCoordinator(sender: sender, store: second, planner: .init(), logger: Logger(label: "B"), direct: peer)
        let phone = Device(token: "one", environment: .sandbox, pushToStartToken: "start")
        try await phones.register(phone)
        _ = try await phones.printerPreference(.init(scope: scope, deviceToken: phone.token, enabled: true), for: b.id)
        let digest = Pairing.digest(phone.token)
        var job = try longJob()
        await sender.setChannelWorks()
        var preparing = try snapshot(.prepare, layer: 0, percent: 0)
        preparing.taskID = nil
        preparing.jobName = nil
        await relay.progress(preparing, now: t0)
        await relay.progress(job, now: t0 + 10)
        let first = try #require(await peer.channel(digest, for: job, in: second, environment: .sandbox))
        let due = t0 + rollover
        await sender.setUnreachable(true)
        await relay.progress(job, now: due)
        #expect(await peer.channel(digest, for: job, in: second, environment: .sandbox) == first)
        #expect(await sender.deleted.isEmpty)
        await sender.setUnreachable(false)
        await relay.progress(job, now: due + 185)
        let next = try #require(await peer.channel(digest, for: job, in: second, environment: .sandbox))
        #expect(next != first)
        #expect(await sender.sent.filter { $0.event == "start" }.count == 2)
        #expect(await sender.sent.filter { $0.event == "end" && $0.target == first }.count == 1)
        let start = try #require(await sender.sent.last { $0.event == "start" })
        let attrs = try #require(start.aps["attributes"] as? [String: Any])
        #expect(attrs["scope"] as? String == scope)
        #expect(attrs["taskID"] as? String == "42")
        #expect(attrs["runID"] as? String == Pushes.activityID(next))
        job.gcodeState = .finish
        await relay.handle(event(.finished), snapshot: job, now: due + 185)
        let final = try #require(await sender.sent.last { $0.target == next })
        #expect(final.event == "end")
        #expect((final.aps["timestamp"] as? Int ?? 0) > (start.aps["timestamp"] as? Int ?? 0))
        #expect(await phones.state.channels.isEmpty)
    }

    @Test func disabledPrinterDrainsUncertainHandoffEvenWhenOffline() async throws {
        let sender = FakeSender()
        let (c, store, dir) = try coordinator(sender)
        defer { try? FileManager.default.removeItem(at: dir) }
        try await startJob(sender, store, c)
        let at = t0 + rollover
        try await store.stageReplacement("pending", for: .sandbox, at: at, content: .init(try longJob(), now: at))
        await sender.setUnreachable(true)
        #expect(await !store.retirePrinter(using: sender, now: at))
        let disk = try DeviceStore(directory: dir)
        await sender.setUnreachable(false)
        #expect(await disk.retirePrinter(using: sender, now: at + 60))
        #expect(await Set(sender.deleted) == ["chan-sandbox-1", "pending"])
        #expect(await sender.sent.filter { $0.event == "end" }.count == 2)
        #expect(await disk.state.channelEnds?.isEmpty == true)
    }

    @Test func existingChannelsGetOneConservativeClock() async throws {
        let sender = FakeSender()
        let (c, store, dir) = try coordinator(sender)
        defer { try? FileManager.default.removeItem(at: dir) }
        try await startJob(sender, store, c)
        let file = dir.appendingPathComponent("state.json")
        var legacy = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        legacy.removeValue(forKey: "channelStarts")
        try JSONSerialization.data(withJSONObject: legacy).write(to: file)
        let old = try DeviceStore(directory: dir)
        let first = await restarted(sender, old)
        let job = try longJob(), date = t0 + 100
        await first.progress(job, now: date)
        #expect(await old.state.channelStarts?[.sandbox] == date)
        let loaded = try DeviceStore(directory: dir)
        let second = await restarted(sender, loaded)
        await second.progress(job, now: date + rollover - 1)
        #expect(await sender.channelsMade == 1)
        await second.progress(job, now: date + rollover)
        #expect(await sender.channelsMade == 2)
    }

}

private extension FakeSender.Sent {
    var aps: [String: Any] { request.payload.dictionary["aps"] as? [String: Any] ?? [:] }
    var event: String? { aps["event"] as? String }
    var content: [String: Any] { aps["content-state"] as? [String: Any] ?? [:] }
}

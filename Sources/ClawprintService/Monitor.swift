import BambuKit
import Foundation
import Synchronization

/// Holds what the service knows about the printer: its merged state and the event engine.
/// Fed raw MQTT payloads by `PrinterConnection`. Events go out on `events`, so a slow consumer
/// (pushes, the log) never holds up taking in reports or the clock they're judged by.
public actor Monitor {
    /// An event with the printer as it was when the event happened (a pause's Live Activity
    /// update mustn't show the printer already resumed).
    public struct Emitted: Sendable {
        public var event: PrinterEvent
        public var snapshot: PrinterSnapshot?
    }

    nonisolated let videoSession = CameraSession()
    private var state = PrinterState()
    private var alerts = CurrentAlerts()
    /// Retained by work crossing actor boundaries. A new job, tray, command
    /// reservation or disconnect invalidates the old report synchronously.
    final class Revision: Sendable {
        private let live = Mutex(true)
        func end() { live.withLock { $0 = false } }
        func current() -> Bool { live.withLock { $0 } }
    }
    struct Lease: Sendable {
        let revision: Revision
        let deadline: ContinuousClock.Instant
        var current: Bool { .now < deadline && revision.current() }
    }
    private var revision = Revision()
    private var version = UUID() {
        didSet { revision.end(); revision = Revision() }
    }
    private var lastCommand: Date?
    private var awaitingBaseline = false
    var ready: Bool { !awaitingBaseline && hasBaseline }

    func disconnected() {
        videoSession.disconnect()
        awaitingBaseline = true
        version = UUID()
    }

    struct Report: Sendable {
        let printer: PrinterSnapshot?
        let last: Date?
        let alerts: [ClawprintAPI.PrinterAlert]
        let version: UUID
        var firstLayerChecked = false
        var ready = true

        func recent(at now: Date, within limit: TimeInterval) -> Bool {
            guard ready, printer != nil, let last else { return false }
            return (-1..<limit).contains(now.timeIntervalSince(last))
        }
    }

    var report: Report { Report(printer:snapshot,last:lastReportAt,alerts:alerts.list,version:version,
                                firstLayerChecked:engine.firstLayerChecked,ready:ready) }

    func setAlert(_ change: ClawprintAPI.AlertChange, at date: Date = .now, authorization: PrinterAuthorization = .init()) throws {
        try authorization.requireCurrent()
        if let v = authorization.version { try checkVersion(v, reserve: false, now: date) }
        guard report.recent(at:date,within:30) else { throw InventoryConflict("Waiting for fresh printer status.") }
        try alerts.set(change)
    }

    /// Reserve once after confirmation. Two simultaneous editors can't both
    /// send a command for the same state before the printer responds.
    @discardableResult
    func checkVersion(_ expected: UUID, reserve: Bool, now: Date = .now) throws -> Lease {
        guard expected == version, report.recent(at:now,within:12) else {
            throw InventoryConflict("The printer status changed. Reopen the control and check again.")
        }
        if reserve {
            guard lastCommand.map({ now.timeIntervalSince($0) >= 3 }) ?? true else {
                throw InventoryConflict("Waiting for the previous command. Check the printer before trying again.")
            }
            lastCommand = now
            version = UUID()
        }
        let age = max(0, now.timeIntervalSince(lastReportAt ?? now))
        return Lease(revision: revision, deadline: .now + .seconds(min(3, 12 - age)))
    }
    private var engine = EventEngine()
    public nonisolated let events: AsyncStream<Emitted>
    private let continuation: AsyncStream<Emitted>.Continuation

    public init() {
        (events, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(256))
    }

    private var shortage: (message: String, until: Date)?

    public var snapshot: PrinterSnapshot? {
        guard hasBaseline else { return nil }
        var result = state.snapshot
        if result.isPrinting || result.gcodeState == .failed {
            var hints = engine.activityHints
            hints.shortage = shortage?.message
            result.activityHints = hints
        }
        return result
    }
    public var lastReportAt: Date? { engine.lastMessageAt }

    /// The engine starts once a report has said what the printer is doing; a partial report
    /// (temperatures only) right after start-up mustn't pass for "idle".
    private var hasBaseline: Bool { state.raw["gcode_state"] != nil }

    /// One message from `device/<serial>/report`, with the time it arrived. Returns the events
    /// it caused (also sent on `events`), for tests.
    @discardableResult
    public func receive(_ payload: Data, at now: Date) -> [PrinterEvent] {
        let previous = snapshot
        let gap = lastReportAt.map { now.timeIntervalSince($0) } ?? .infinity
        if awaitingBaseline {
            var incoming = PrinterState()
            guard (try? incoming.apply(data: payload)) == .status,
                  incoming.raw["gcode_state"]?.string?.isEmpty == false else { return [] }
            guard PrinterState.isFullReport(incoming.raw) else { return [] }
            state = incoming
            awaitingBaseline = false
        } else {
            guard (try? state.apply(data: payload)) == .status, hasBaseline else { return [] }
        }
        videoSession.verified()
        let fresh = state.snapshot
        let newJob = previous?.isPrinting != fresh.isPrinting ||
            (previous?.taskID != nil && fresh.taskID != nil && previous?.taskID != fresh.taskID) ||
            (previous?.jobName != nil && fresh.jobName != nil && previous?.jobName != fresh.jobName)
        if gap < 0 || gap >= 12 || previous.map(ControlState.init) != ControlState(fresh) ||
            ((fresh.layer ?? 0) > 0 && (previous?.layer ?? 0) > (fresh.layer ?? 0)) ||
            fresh.ams.contains(where: { u in
                guard let minutes = u.drying?.minutesLeft,
                      let old = previous?.ams.first(where: { $0.id == u.id })?.drying?.minutesLeft else { return false }
                return minutes > old + 1
            }) {
            version = UUID()
        }
        // An estimate is useful during setup, not after a swap, a pause or
        // a real runout. Never let it obscure the remainder of a long print.
        if let estimate = shortage, newJob || now >= estimate.until || fresh.gcodeState == .pause
            || fresh.reportedRunout || gap < 0 || gap >= 120
            || previous.map({ ControlState($0).units.map(\.bays) }) != ControlState(fresh).units.map(\.bays) {
            shortage = nil
        }
        alerts.observe(fresh,now:now,reset:gap < 0 || gap >= 120 || newJob)
        return emit(engine.observe(fresh, at: now))
    }

    /// Call every few seconds so silence from the printer is noticed.
    @discardableResult
    public func tick(now: Date) -> [PrinterEvent] {
        emit(engine.tick(now: now))
    }

    /// The ledger marks the estimate checked before submitting its one alert.
    public func reportShortage(_ event: PrinterEvent) {
        guard event.kind == .filamentShortage, let p = snapshot, p.isPrinting,
              event.taskID == p.taskID, event.jobName == p.jobName else { return }
        if let detail = event.detail, p.gcodeState != .pause, !p.reportedRunout {
            shortage = (detail, event.at + 300)
        }
        _ = emit([event])
    }

    public func finish() { continuation.finish() }

    private func emit(_ events: [PrinterEvent]) -> [PrinterEvent] {
        let snapshot = self.snapshot
        for e in events { continuation.yield(Emitted(event: e, snapshot: snapshot)) }
        return events
    }
}

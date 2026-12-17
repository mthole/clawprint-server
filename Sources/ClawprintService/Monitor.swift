import BambuKit
import Foundation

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

    private var state = PrinterState()
    private var engine = EventEngine()
    public nonisolated let events: AsyncStream<Emitted>
    private let continuation: AsyncStream<Emitted>.Continuation

    public init() {
        (events, continuation) = AsyncStream.makeStream(bufferingPolicy: .unbounded)
    }

    public var snapshot: PrinterSnapshot? { hasBaseline ? state.snapshot : nil }
    public var lastReportAt: Date? { engine.lastMessageAt }

    /// The engine starts once a report has said what the printer is doing; a partial report
    /// (temperatures only) right after start-up mustn't pass for "idle".
    private var hasBaseline: Bool { state.raw["gcode_state"] != nil }

    /// One message from `device/<serial>/report`, with the time it arrived. Returns the events
    /// it caused (also sent on `events`), for tests.
    @discardableResult
    public func receive(_ payload: Data, at now: Date) -> [PrinterEvent] {
        guard (try? state.apply(data: payload)) == .status, hasBaseline else { return [] }
        return emit(engine.observe(state.snapshot, at: now))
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
        _ = emit([event])
    }

    public func finish() { continuation.finish() }

    private func emit(_ events: [PrinterEvent]) -> [PrinterEvent] {
        let snapshot = self.snapshot
        for e in events { continuation.yield(Emitted(event: e, snapshot: snapshot)) }
        return events
    }
}

import BambuKit
import Crypto
import Foundation

/// Builds the APNs payloads. Pure: tested without APNs.
public enum Pushes {
    /// Notification categories the app registers, with the buttons each shows.
    public enum Category: String, Sendable {
        /// Pause, Stop (Stop asks for Face ID).
        case running = "PRINT_RUNNING"
        /// Resume, Stop.
        case paused = "PRINT_PAUSED"
    }

    static func category(for event: PrinterEvent) -> Category? {
        switch event.actions {
        case [.pause, .stop]: .running
        case [.resume, .stop]: .paused
        default: nil
        }
    }

    /// The alert for an event. `threadID` groups one print's alerts.
    public static func alert(for event: PrinterEvent, scope: String? = nil, controls: Bool = true,
                             target: String? = nil) -> APNsRequest {
        var alert: [String: Any] = ["title": event.title, "body": event.body]
        if let job = event.jobName { alert["subtitle"] = PrintName.display(job) }
        var aps: [String: Any] = [
            "alert": alert,
            "sound": "default",
            "interruption-level": event.urgency == .timeSensitive ? "time-sensitive" : event.urgency.rawValue,
            "thread-id": "print-" + (event.jobName ?? "printer"),
        ]
        if controls, let category = category(for: event) {
            aps["category"] = target == nil ? category.rawValue : category.rawValue + "_TARGETED"
        }
        var eventInfo: [String: Any] = ["id": event.id, "kind": event.kind.rawValue]
        // The app sends it back with Pause/Resume/Stop, so an old alert can't act on a newer print.
        if let task = event.taskID { eventInfo["taskID"] = task }
        if let target {
            eventInfo["target"] = target
            aps["mutable-content"] = 1
            aps["thread-id"] = "printer-" + target
        }
        if let scope {
            eventInfo["scope"] = scope
            aps["thread-id"] = "printer-" + scope
            aps["mutable-content"] = 1
        }
        var payload: [String: Any] = ["event": eventInfo]
        if event.wantsSnapshot {
            // The Notification Service Extension fetches /v1/snapshot.jpg?event=<id> and attaches it.
            aps["mutable-content"] = 1
        }
        payload["aps"] = aps
        return APNsRequest(
            pushType: .alert,
            priority: event.urgency == .passive ? 5 : 10,
            collapseID: collapseID(for: event).map { key in
                guard let identity = scope ?? target else { return key }
                return Pairing.digest(identity + "/" + key)
            },
            expiration: event.at.addingTimeInterval(6 * 3600),
            payload: JSONObject(try! JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]))
        )
    }

    /// A newer alert of the same sort replaces the older one on the phone. ASCII and short
    /// (APNs allows 64 bytes): the job is hashed.
    static func collapseID(for event: PrinterEvent) -> String? {
        let job = SHA256.hash(data: Data((event.taskID ?? event.jobName ?? "").utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return switch event.kind {
        case .hmsWarning: "hms-\(event.code.map { String($0.prefix(40)) } ?? "")"
        case .printingWithoutFilament: "no-filament-\(job)"
        case .offlineMidPrint: "offline-\(job)"
        case .paused: "paused-\(job)"
        default: nil
        }
    }

    static func activityID(_ channel: String) -> String { Pairing.digest("activity-run/" + channel) }

    public enum ActivityEvent: String, Sendable { case start, update, end }

    /// A Live Activity push. `start` carries the attributes, an alert, and either the channel
    /// to listen on or a request for a per-activity token.
    public static func activity(
        _ event: ActivityEvent,
        content: PrintActivityAttributes.ContentState,
        at now: Date,
        priority: Int,
        attributes: PrintActivityAttributes? = nil,
        alert: (title: String, body: String)? = nil,
        channelID: String? = nil,
        taskID: String? = nil,
        dismissAt: Date? = nil,
        scope: String? = nil
    ) -> APNsRequest {
        // Default JSONEncoder: ActivityKit decodes content dates as seconds since 2001.
        let contentJSON = try! JSONSerialization.jsonObject(with: JSONEncoder().encode(content))
        var aps: [String: Any] = [
            "timestamp": Int(now.timeIntervalSince1970),
            "event": event.rawValue,
            "content-state": contentJSON,
        ]
        if event != .end { aps["stale-date"] = Int(now.addingTimeInterval(10 * 60).timeIntervalSince1970) }
        if let dismissAt { aps["dismissal-date"] = Int(dismissAt.timeIntervalSince1970) }
        if let alert { aps["alert"] = ["title": alert.title, "body": PrintName.display(alert.body)] }
        if event == .start, let attributes {
            aps["attributes-type"] = "PrintActivityAttributes"
            var values = ["jobName": attributes.jobName, "printerName": attributes.printerName]
            values["taskID"] = taskID
            values["scope"] = scope
            values["runID"] = channelID.map(activityID)
            if let channelID {
                // A phone may see both cards before the old dismissal arrives.
                // Only include a fingerprint in the app-visible attributes.
                values["channelKey"] = SHA256.hash(data: Data(channelID.utf8)).prefix(12)
                    .map { String(format: "%02x", $0) }.joined()
                aps["input-push-channel"] = channelID
            } else {
                aps["input-push-token"] = 1
            }
            aps["attributes"] = values
        }
        return APNsRequest(
            pushType: .liveactivity,
            priority: priority,
            // Broadcasts must carry an expiration; an hour covers a phone briefly offline.
            expiration: now.addingTimeInterval(3600),
            payload: JSONObject(try! JSONSerialization.data(withJSONObject: ["aps": aps], options: [.sortedKeys]))
        )
    }
}

/// Decides when the Live Activity starts, updates and ends. Pure, like the event engine.
///
/// - Starts on `started`.
/// - Priority 10 update on a change of phase (paused, resumed, a problem); priority 5 for
///   progress, at most once a minute, and only when the layer or percent moved.
/// - Ends on finished, failed or canceled, left on screen for 30 minutes.
/// - A refresh at least every 8 minutes while printing, so a long pause or layer doesn't look
///   stale (the stale date is 10 minutes ahead).
public struct ActivityPlanner: Codable, Sendable {
    public enum Push: Sendable, Equatable {
        case start(PrintActivityAttributes, PrintActivityAttributes.ContentState, alert: String)
        case update(PrintActivityAttributes.ContentState, priority: Int)
        case end(PrintActivityAttributes.ContentState, dismissAt: Date)
    }

    public private(set) var active: PrintActivityAttributes?
    /// The print run the activity is for (`task_id`), to notice a different print after a restart.
    public private(set) var activeTaskID: String?
    /// PREPARE can precede both identifiers. A real job named "Print" must
    /// still be distinguished from our temporary display label.
    private var missingJobName: Bool?
    public private(set) var lastSent: PrintActivityAttributes.ContentState?
    public private(set) var lastProgressAt: Date?
    /// The last end sent, for a phone whose activity token arrives after it.
    public private(set) var lastEnd: Ended?
    public var progressEvery: TimeInterval = 60
    public var refreshEvery: TimeInterval = 8 * 60

    public struct Ended: Codable, Sendable, Equatable {
        public var content: PrintActivityAttributes.ContentState
        public var dismissAt: Date
    }

    // Saved in state.json: every field optional on the way in, so a file from an older version
    // still loads; the timings are settings, not state, and aren't saved.
    private enum CodingKeys: String, CodingKey { case active, activeTaskID, missingJobName, lastSent, lastProgressAt, lastEnd }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        active = try c.decodeIfPresent(PrintActivityAttributes.self, forKey: .active)
        activeTaskID = try c.decodeIfPresent(String.self, forKey: .activeTaskID)
        missingJobName = try c.decodeIfPresent(Bool.self, forKey: .missingJobName)
        lastSent = try c.decodeIfPresent(PrintActivityAttributes.ContentState.self, forKey: .lastSent)
        lastProgressAt = try c.decodeIfPresent(Date.self, forKey: .lastProgressAt)
        lastEnd = try c.decodeIfPresent(Ended.self, forKey: .lastEnd)
    }

    public init() {}

    public mutating func handle(_ event: PrinterEvent, snapshot s: PrinterSnapshot, now: Date) -> [Push] {
        // A delayed camera/alert delivery from a different job must never
        // annotate the new job's activity.
        if event.kind != .started, let activeTaskID,
           [event.taskID, s.taskID].compactMap({ $0 }).contains(where: { $0 != activeTaskID }) {
            return []
        }
        switch event.kind {
        case .started:
            let name = event.jobName ?? s.jobName
            let attributes = PrintActivityAttributes(jobName: name ?? "Print",
                printerName: ProcessInfo.processInfo.environment["PRINTER_NAME"] ?? "Printer")
            let content = PrintActivityAttributes.ContentState(s, now: now)
            var pushes: [Push] = []
            if active != nil, let last = lastSent { pushes += end(last, now: now) } // never ended
            active = attributes
            activeTaskID = event.taskID ?? s.taskID
            missingJobName = name == nil ? true : nil
            lastSent = content
            lastProgressAt = now
            lastEnd = nil
            return pushes + [.start(attributes, content, alert: event.title)]
        case .finished, .failed, .canceled:
            guard active != nil else { return [] }
            var content = PrintActivityAttributes.ContentState(s, now: now, previous: lastSent, event: event)
            content.phase = event.kind == .finished ? .finished : event.kind == .failed ? .failed : .canceled
            content.endsAt = nil
            content.attention = nil
            if event.kind != .failed { content.note = nil }
            if event.kind == .finished { content.percent = 100 }
            return end(content, now: now)
        case .paused, .printingWithoutFilament, .hmsWarning, .offlineMidPrint, .filamentShortage, .resumed:
            guard active != nil, s.isPrinting else { return [] }
            let content = PrintActivityAttributes.ContentState(s, now: now, previous: lastSent, event: event)
            // The periodic check may already have sent this transition. Ordinary
            // alert delivery is independent and keeps its normal per-phone rules.
            guard statusChanged(content) else { return [] }
            return send(content, priority: 10, now: now)
        case .firstLayerDone:
            return []
        }
    }

    func matchesRun(_ s: PrinterSnapshot) -> Bool {
        guard let active else { return false }
        if let task = s.taskID, let expected = activeTaskID { return task == expected }
        if let job = s.jobName, missingJobName != true { return job == active.jobName }
        return true
    }

    private mutating func learnIdentity(_ s: PrinterSnapshot) {
        if activeTaskID == nil { activeTaskID = s.taskID }
        if missingJobName == true, let job = s.jobName {
            active?.jobName = job
            missingJobName = nil
        }
    }

    private func statusChanged(_ content: PrintActivityAttributes.ContentState) -> Bool {
        content.phase != lastSent?.phase || content.attention != lastSent?.attention || content.note != lastSent?.note
    }

    /// Used for replacement channels, late joins and ordinary progress alike.
    func current(_ snapshot: PrinterSnapshot, now: Date) -> PrintActivityAttributes.ContentState {
        .init(snapshot, now: now, previous: matchesRun(snapshot) ? lastSent : nil)
    }

    /// Call with each new snapshot (or every few seconds).
    public mutating func progress(_ s: PrinterSnapshot, now: Date) -> [Push] {
        guard s.isPrinting, matchesRun(s) else { return [] }
        learnIdentity(s)
        let content = current(s, now: now)
        guard let last = lastSent else { return send(content, priority: 5, now: now) }
        if statusChanged(content) { return send(content, priority: 10, now: now) }
        let since = now.timeIntervalSince(lastProgressAt ?? .distantPast)
        let etaMoved = switch (content.endsAt, last.endsAt) {
        case let (a?, b?): abs(a.timeIntervalSince(b)) > 120
        case (nil, nil): false
        default: true
        }
        let moved = content.layer != last.layer || content.percent != last.percent || etaMoved
        if (moved && since >= progressEvery) || since >= refreshEvery {
            return send(content, priority: 5, now: now)
        }
        return []
    }

    /// Once, with the first full report after the service starts: an activity left from before
    /// a restart whose print is over, or that belongs to a different print, is ended.
    public mutating func reconcile(_ s: PrinterSnapshot, now: Date) -> [Push] {
        guard active != nil, let last = lastSent else { return [] }
        let otherPrint = !matchesRun(s)
        guard otherPrint || !s.isPrinting else {
            learnIdentity(s)
            return []
        }
        var content = last
        content.endsAt = nil
        content.attention = nil
        if otherPrint {
            // How it ended isn't known; don't claim it's still printing.
            content.phase = .canceled
            content.note = "Ended while Clawprint was offline."
        } else {
            let terminal = PrintActivityAttributes.ContentState(s, now: now)
            content.phase = s.gcodeState == .finish ? .finished
                : s.gcodeState == .failed ? terminal.phase : .canceled
            content.note = content.phase == .failed ? terminal.note : nil
            if content.phase == .finished { content.percent = 100 }
        }
        return end(content, now: now, dismissAfter: 10 * 60)
    }

    private mutating func end(_ content: PrintActivityAttributes.ContentState, now: Date,
                              dismissAfter: TimeInterval = 30 * 60) -> [Push] {
        active = nil
        activeTaskID = nil
        missingJobName = nil
        lastSent = nil
        let dismissAt = now.addingTimeInterval(dismissAfter)
        lastEnd = Ended(content: content, dismissAt: dismissAt)
        return [.end(content, dismissAt: dismissAt)]
    }

    private mutating func send(_ content: PrintActivityAttributes.ContentState, priority: Int, now: Date) -> [Push] {
        lastSent = content
        lastProgressAt = now
        return [.update(content, priority: priority)]
    }
}

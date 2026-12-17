import BambuKit
import Foundation

/// Runs the event engine over a recording (`scripts/record-mqtt.py`'s JSONL: `{"t", "msg"}`),
/// ticking between messages as the service would, and returns the events.
public func replay(_ url: URL) async throws -> [PrinterEvent] {
    let monitor = Monitor()
    var events: [PrinterEvent] = []
    // Reads it whole: a two-hour recording is ~80 MB, fine for a dev tool on a Mac or the local host.
    let text = try String(contentsOf: url, encoding: .utf8)
    var nextTick: Date?
    for line in text.split(separator: "\n") {
        guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              let t = object["t"] as? Double, let msg = object["msg"] as? [String: Any],
              let payload = try? JSONSerialization.data(withJSONObject: msg)
        else { continue }
        let now = Date(timeIntervalSince1970: t)
        // Tick every 5 s on its own schedule, as the service does, through to this message.
        var tick = nextTick ?? now
        while tick <= now {
            events += await monitor.tick(now: tick)
            tick.addTimeInterval(5)
        }
        nextTick = tick
        events += await monitor.receive(payload, at: now)
    }
    return events
}

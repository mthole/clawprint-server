import BambuKit
import Foundation

/// Appends each event to `events.jsonl` in the data directory: a record of what the service
/// would have pushed. The app displays the same events in local mode.
public actor EventLog {
    private let url: URL
    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.sortedKeys]
        return e
    }()

    public init(directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        url = directory.appendingPathComponent("events.jsonl")
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
    }

    public func append(_ event: PrinterEvent) throws {
        var line = try encoder.encode(event)
        line.append(0x0A)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: line)
    }

    /// Every event; a line that doesn't decode is skipped, not fatal.
    public func all() throws -> [PrinterEvent] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try Data(contentsOf: url)
            .split(separator: 0x0A)
            .compactMap { try? decoder.decode(PrinterEvent.self, from: Data($0)) }
    }
}

import Foundation

/// Durable storage for job records.
///
/// The runtime writes the whole record set after every change. That costs
/// O(records) per write, which is fine at the sizes `RuntimeConfiguration`
/// allows (a few hundred records), and it means one successful write repairs
/// any earlier failed one: there is no log to replay and no partial state.
///
/// The runtime calls these methods synchronously from its actor, so a journal
/// does not need its own locking against the runtime. `FileToolJournal` does
/// blocking file I/O there on purpose: a few kilobytes, written atomically.
public protocol ToolJournal: Sendable {
    func load() throws -> [ToolJobRecord]
    func save(_ records: [ToolJobRecord]) throws
}

public enum JournalError: Error, Equatable, Sendable {
    /// The file was written by a newer version of this package. Refusing to read
    /// it means refusing to overwrite it with an older format.
    case unsupportedFormat(found: Int, supported: Int)
    /// Two records share a `tool_use_id`.
    case duplicateRecord(ToolUseID)
}

/// Keeps records in memory. For previews and tests; nothing survives the process.
public final class InMemoryToolJournal: ToolJournal, @unchecked Sendable {
    // @unchecked: every access to `records` goes through `lock`.
    private let lock = NSLock()
    private var records: [ToolJobRecord]

    public init(records: [ToolJobRecord] = []) { self.records = records }

    public func load() throws -> [ToolJobRecord] { lock.withLock { records } }
    public func save(_ records: [ToolJobRecord]) throws { lock.withLock { self.records = records } }
}

/// One JSON file, replaced atomically on every save.
///
/// Atomic replacement (write to a temporary file, then rename) means a crash
/// mid-write leaves the previous complete file, never a torn one.
///
/// The default protection class is "complete until first user authentication":
/// a tool that finishes in the background while the screen is locked can still
/// record its result. Pass `.completeFileProtection` if your tool inputs are
/// sensitive enough that the journal must be unreadable whenever the device is
/// locked; a save made while locked then fails, is counted in
/// `RuntimeMetrics.journalWriteFailures`, and the next successful save writes the full set.
public struct FileToolJournal: ToolJournal {
    public static let formatVersion = 1

    public let url: URL
    public let protection: Data.WritingOptions

    public init(url: URL, protection: Data.WritingOptions = .completeFileProtectionUntilFirstUserAuthentication) {
        self.url = url
        self.protection = protection
    }

    private struct FileContents: Codable {
        var formatVersion: Int
        var records: [ToolJobRecord]
    }

    private struct VersionProbe: Decodable {
        var formatVersion: Int
    }

    public func load() throws -> [ToolJobRecord] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        let probe = try decoder.decode(VersionProbe.self, from: data)
        guard probe.formatVersion <= Self.formatVersion else {
            throw JournalError.unsupportedFormat(found: probe.formatVersion, supported: Self.formatVersion)
        }
        let records = try decoder.decode(FileContents.self, from: data).records
        var seen = Set<ToolUseID>()
        for record in records where !seen.insert(record.id).inserted {
            throw JournalError.duplicateRecord(record.id)
        }
        return records
    }

    public func save(_ records: [ToolJobRecord]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let sorted = records.sorted { $0.submittedSequence < $1.submittedSequence }
        let data = try encoder.encode(FileContents(formatVersion: Self.formatVersion, records: sorted))
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: protection.union(.atomic))
    }
}

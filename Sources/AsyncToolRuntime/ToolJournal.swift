import Foundation

/// Durable storage for job records.
///
/// The runtime writes the whole record set after every change. That costs
/// O(records) per write, which is fine at the sizes `RuntimeConfiguration`
/// allows (a few hundred records, inputs capped at `maxInputBytes`), and it
/// means one successful write repairs any earlier failed one: there is no log
/// to replay and no partial state.
///
/// The runtime calls these methods synchronously from its actor, so a journal
/// does not need its own locking against the runtime. `FileToolJournal` does
/// blocking file I/O there on purpose: a small file, written atomically.
/// A journal is not shared: use one `ToolRuntime` per journal per process, and
/// do not open the same file from an app extension.
public protocol ToolJournal: Sendable {
    func load() throws -> [ToolJobRecord]
    /// Must either store the whole set durably and return, or throw having
    /// changed nothing the next `load()` would see. Never throw after the new
    /// contents are visible: the runtime treats a throw as "this change did not
    /// happen" and tells the user and the model so.
    func save(_ records: [ToolJobRecord]) throws
}

public enum JournalError: Error, Equatable, Sendable {
    /// The file was written by a newer version of this package. Refusing to read
    /// it means refusing to overwrite it with an older format.
    case unsupportedFormat(found: Int, supported: Int)
    /// Two records share a `tool_use_id`.
    case duplicateRecord(ToolUseID)
    /// A record breaks the lifecycle's own rules (for example settled with no
    /// outcome), so it could never be answered. Refusing it beats owing a result
    /// forever.
    case invalidRecord(ToolUseID)
}

extension ToolJobRecord {
    /// The shape every record produced by `applying(_:)` has.
    var isWellFormed: Bool {
        guard attempt >= 0 else { return false }
        switch phase {
        case .settled:
            return outcome != nil && settledSequence != nil
        case .awaitingApproval, .queued, .running:
            return outcome == nil && delivery == .pending
        }
    }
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
/// What it survives: atomic replacement (write a temporary file, then rename)
/// means a process kill mid-write leaves the previous complete file, never a
/// torn one. It does not `fsync`, so a power loss or kernel panic straight
/// after a save can lose that save.
///
/// What it stores: tool inputs and outputs in plain JSON (for example a health
/// summary a tool returned), for unfinished calls and for up to
/// `maxRetainedHandedOffJobs` finished ones. By default the file is excluded
/// from iCloud and device backups.
///
/// The default protection class is "complete until first user authentication":
/// a tool that finishes in the background while the screen is locked can still
/// record its result. With `.completeFileProtection` the file cannot be read or
/// written while the device is locked, so while locked: `ToolRuntime.init`
/// throws; `submit`, `approve`, `deny`, `cancel` and `closeSession` refuse;
/// queued calls fail instead of starting; `pendingDeliveries()` offers nothing
/// until a write succeeds; and other writes are counted in
/// `RuntimeMetrics.journalWriteFailures` and repaired by the next successful save.
public struct FileToolJournal: ToolJournal {
    public static let formatVersion = 1

    public let url: URL
    public let protection: Data.WritingOptions
    public let excludeFromBackup: Bool

    public init(
        url: URL,
        protection: Data.WritingOptions = .completeFileProtectionUntilFirstUserAuthentication,
        excludeFromBackup: Bool = true
    ) {
        self.url = url
        self.protection = protection
        self.excludeFromBackup = excludeFromBackup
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
        try ToolRuntime.validate(records)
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
        if excludeFromBackup {
            // Set after every save: the atomic rename replaces the file, and with it
            // the attribute. Not fatal: the new contents are already on disk, and
            // reporting this save as failed would make the runtime undo a change
            // the next process will see.
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var target = url
            try? target.setResourceValues(values)
        }
    }
}

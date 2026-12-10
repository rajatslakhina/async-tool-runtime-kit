import XCTest
@testable import AsyncToolRuntime

final class JournalAndValueTests: XCTestCase {
    // XCTest creates a fresh instance per test, so each test gets its own directory.
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    private var fileURL: URL { directory.appendingPathComponent("nested/jobs.json") }

    private func sampleRecord(_ id: String = "toolu_1", sequence: UInt64 = 0) -> ToolJobRecord {
        ToolJobRecord(
            id: toolID(id), toolName: "scan",
            input: .object(["range": .array([.number(1), .number(2.5)]), "deep": .bool(true), "note": .null]),
            cursor: mainCursor, phase: .settled,
            outcome: .timedOut(afterMilliseconds: 1_500), delivery: .dropped(.sessionEnded),
            attempt: 2, submittedSequence: sequence, settledSequence: sequence + 1)
    }

    func testFileJournalRoundTripsAndCreatesItsDirectory() throws {
        let journal = FileToolJournal(url: fileURL)
        XCTAssertEqual(try journal.load(), [], "a missing file is an empty journal")
        let records = [sampleRecord("toolu_2", sequence: 5), sampleRecord("toolu_1", sequence: 1)]
        try journal.save(records)
        let loaded = try journal.load()
        XCTAssertEqual(loaded.map(\.id.rawValue), ["toolu_1", "toolu_2"], "saved in submission order")
        XCTAssertEqual(Set(loaded), Set(records))
    }

    func testFileJournalRefusesANewerFormatInsteadOfOverwritingIt() throws {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"formatVersion": 2, "records": [], "newField": true}"#.utf8).write(to: fileURL)
        XCTAssertThrowsError(try FileToolJournal(url: fileURL).load()) { error in
            XCTAssertEqual(error as? JournalError, .unsupportedFormat(found: 2, supported: 1))
        }
        XCTAssertThrowsError(try ToolRuntime(executors: [], journal: FileToolJournal(url: fileURL), cursor: mainCursor))
        let untouched = try String(contentsOf: fileURL, encoding: .utf8)
        XCTAssertTrue(untouched.contains("newField"), "the runtime did not overwrite the newer file")
    }

    func testFileJournalRejectsDuplicateRecordsAndCorruptFiles() throws {
        let journal = FileToolJournal(url: fileURL)
        let record = sampleRecord()
        let encoder = JSONEncoder()
        struct Raw: Encodable { let formatVersion: Int; let records: [ToolJobRecord] }
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(Raw(formatVersion: 1, records: [record, record])).write(to: fileURL)
        XCTAssertThrowsError(try journal.load()) { error in
            XCTAssertEqual(error as? JournalError, .duplicateRecord(record.id))
        }
        try Data("{ not json".utf8).write(to: fileURL)
        XCTAssertThrowsError(try journal.load())
    }

    func testJSONValueDecodesEveryKindAndRejectsNonFiniteNumbers() throws {
        let json = #"{"a": [1, 2.5, "s", true, null, {"b": false}]}"#
        let value = try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))
        XCTAssertEqual(value, .object(["a": .array([.number(1), .number(2.5), .string("s"), .bool(true), .null,
                                                     .object(["b": .bool(false)])])]))
        XCTAssertTrue(value.isEncodableAsJSON)
        XCTAssertFalse(JSONValue.object(["x": .array([.number(.infinity)])]).isEncodableAsJSON)
        XCTAssertFalse(JSONValue.number(.nan).isEncodableAsJSON)
        let roundTrip = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(value))
        XCTAssertEqual(roundTrip, value)
    }

    func testToolUseIDValidation() throws {
        XCTAssertNil(ToolUseID(""))
        XCTAssertNil(ToolUseID("   \n"))
        XCTAssertNil(ToolUseID(String(repeating: "a", count: ToolUseID.maxLength + 1)))
        XCTAssertNotNil(ToolUseID(String(repeating: "a", count: ToolUseID.maxLength)))
        XCTAssertThrowsError(try JSONDecoder().decode(ToolUseID.self, from: Data(#""""#.utf8)))
        XCTAssertEqual(try JSONDecoder().decode(ToolUseID.self, from: Data(#""toolu_9""#.utf8)).rawValue, "toolu_9")
    }

    func testPolicyClampsOutOfRangeValues() {
        let policy = ToolPolicy(maxConcurrent: -3, timeout: .seconds(-10))
        XCTAssertEqual(policy.maxConcurrent, 1)
        XCTAssertEqual(policy.timeout, ToolPolicy.minTimeout)
        XCTAssertEqual(ToolPolicy(timeout: .seconds(10_000_000)).timeout, ToolPolicy.maxTimeout)
        XCTAssertEqual(ToolPolicy(timeout: .milliseconds(2_750)).timeoutMilliseconds, 2_750)
        XCTAssertEqual(ToolPolicy(timeout: .seconds(10_000_000)).timeoutMilliseconds, 86_400_000)
        let config = RuntimeConfiguration(maxPendingJobs: 0, maxRetainedHandedOffJobs: -1)
        XCTAssertEqual(config.maxPendingJobs, 1)
        XCTAssertEqual(config.maxRetainedHandedOffJobs, 0)
    }

    func testSaturatingHelpersNeverTrap() {
        XCTAssertEqual(Saturating.add(.max, 1), .max)
        XCTAssertEqual(Saturating.add(.min, -1), .min)
        XCTAssertEqual(Saturating.multiply(.max, 2), .max)
        XCTAssertEqual(Saturating.multiply(.min, 2), .min)
        XCTAssertEqual(Saturating.multiply(-4, 3), -12)
        XCTAssertEqual(Saturating.increment(.max), .max)
        XCTAssertEqual(ToolRuntime.bump(.max), .max)
    }

    func testFirstRegisteredExecutorWinsANameClash() async throws {
        let first = ScriptedExecutor(name: "scan")
        let second = ScriptedExecutor(name: "scan")
        let runtime = try ToolRuntime(executors: [first, second], journal: InMemoryToolJournal(), cursor: mainCursor,
                                      clock: ManualClock())
        _ = await runtime.submit(call("toolu_1", "scan"), cursor: mainCursor)
        await eventually { first.inFlight == 1 }
        XCTAssertEqual(second.callCount, 0)
        first.completeAll()
    }
}

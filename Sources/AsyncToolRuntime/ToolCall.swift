import Foundation

/// The `id` of a `tool_use` block (for example `toolu_01A…`). Every journal
/// record, every delivery and every acknowledgement is keyed by it.
public struct ToolUseID: Hashable, Sendable, Codable, Comparable, CustomStringConvertible {
    /// Longest identifier accepted, in UTF-8 bytes. Real ids are ~30 ASCII
    /// characters; the cap keeps a malformed or hostile response from inflating
    /// the journal.
    public static let maxLength = 256

    public let rawValue: String

    /// Returns nil for an empty, all-whitespace or over-long identifier.
    public init?(_ rawValue: String) {
        guard !rawValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              rawValue.utf8.count <= Self.maxLength else { return nil }
        self.rawValue = rawValue
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let value = ToolUseID(raw) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid tool_use id")
        }
        self = value
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public static func < (lhs: ToolUseID, rhs: ToolUseID) -> Bool { lhs.rawValue < rhs.rawValue }
    public var description: String { rawValue }
}

/// Where in the conversation a tool call was made.
///
/// `sessionID` names the conversation. `branchID` changes when the user edits
/// or regenerates a message at or before the tool call: the assistant turn that
/// contains the `tool_use` block is no longer in the transcript, so a result for
/// it must not be sent (the API would reject a `tool_result` whose `tool_use`
/// is gone, and the model must not see an answer to a question nobody asked).
/// New messages appended after the call do not change the branch: the call is
/// still in history and its result is still wanted.
public struct ConversationCursor: Hashable, Sendable, Codable {
    public let sessionID: String
    public let branchID: String

    public init(sessionID: String, branchID: String) {
        self.sessionID = sessionID
        self.branchID = branchID
    }
}

/// One `tool_use` block, as the app received it.
public struct ToolCall: Hashable, Sendable {
    public let id: ToolUseID
    public let toolName: String
    public let input: JSONValue

    public init(id: ToolUseID, toolName: String, input: JSONValue) {
        self.id = id
        self.toolName = toolName
        self.input = input
    }
}

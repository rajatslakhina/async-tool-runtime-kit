import Foundation

/// A tool call's `input`, as the Messages API sends it: arbitrary JSON.
///
/// The runtime stores it in the journal and compares it to spot a duplicate
/// `tool_use_id` that arrives with different input (a conflict, not a retry).
/// Non-finite numbers cannot be encoded as JSON, so a call carrying one is
/// rejected at submit time instead of being half-persisted. Every number is
/// held as a `Double`, so integers beyond ±2^53 lose precision: pass large
/// identifiers to tools as strings.
public enum JSONValue: Sendable, Hashable, Codable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: JSONValue].self) {
            self = .object(value)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Not a JSON value")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    /// False if any number inside is NaN or infinite (JSON has no spelling for them).
    public var isEncodableAsJSON: Bool {
        switch self {
        case .null, .bool, .string: return true
        case .number(let value): return value.isFinite
        case .array(let values): return values.allSatisfy(\.isEncodableAsJSON)
        case .object(let values): return values.values.allSatisfy(\.isEncodableAsJSON)
        }
    }
}

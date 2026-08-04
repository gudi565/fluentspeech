import Foundation

// Tiny JSON-Schema DSL producing [String: Any] dicts, serialized to Data for StructuredRequest.

public enum Schema {
    public static func object(_ properties: [String: Any], required: [String],
                              additionalProperties: Bool = false) -> [String: Any] {
        [
            "type": "object",
            "properties": properties,
            "required": required,
            "additionalProperties": additionalProperties,
        ]
    }
    public static func string(_ description: String? = nil, allowed: [String]? = nil) -> [String: Any] {
        var d: [String: Any] = ["type": "string"]
        if let description { d["description"] = description }
        if let allowed { d["enum"] = allowed }
        return d
    }
    public static func integer(_ description: String? = nil) -> [String: Any] {
        var d: [String: Any] = ["type": "integer"]; if let description { d["description"] = description }; return d
    }
    public static func number(_ description: String? = nil) -> [String: Any] {
        var d: [String: Any] = ["type": "number"]; if let description { d["description"] = description }; return d
    }
    public static func bool(_ description: String? = nil) -> [String: Any] {
        var d: [String: Any] = ["type": "boolean"]; if let description { d["description"] = description }; return d
    }
    public static func array(_ items: [String: Any], minItems: Int? = nil, description: String? = nil) -> [String: Any] {
        var d: [String: Any] = ["type": "array", "items": items]
        if let minItems { d["minItems"] = minItems }
        if let description { d["description"] = description }
        return d
    }
    public static func anyOf(_ variants: [[String: Any]]) -> [String: Any] { ["anyOf": variants] }
    public static func null() -> [String: Any] { ["type": "null"] }

    public static func encode(_ schema: [String: Any]) throws -> Data { try JSONCoding.encode(schema) }
}

// Decode a Codable from a parsed JSON object.
public extension Decodable {
    static func decode(fromJSONObject object: [String: Any]) throws -> Self {
        let data = try JSONSerialization.data(withJSONObject: object)
        return try JSONDecoder().decode(Self.self, from: data)
    }
}

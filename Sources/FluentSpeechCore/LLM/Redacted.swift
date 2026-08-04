import Foundation

// ARCHITECTURE.md §9.3 — a SINGLE scrubbing helper that ALL networking, error, and log paths route
// through. A unit test asserts no logged payload contains the key. Never log a raw URLRequest.

public enum SecretScrubber {
    private static let sensitiveHeaders: Set<String> = ["authorization", "x-api-key", "proxy-authorization", "cookie"]

    /// Safe to log: redacts sensitive headers, includes method + URL + sanitized header list.
    public static func redacted(_ request: URLRequest) -> String {
        var dump = "\(request.httpMethod ?? "GET") \(request.url?.absoluteString ?? "<no-url>")\n"
        if let headers = request.allHTTPHeaderFields {
            for (k, v) in headers.sorted(by: { $0.key < $1.key }) {
                let value = sensitiveHeaders.contains(k.lowercased()) ? "<redacted>" : v
                dump += "  \(k): \(value)\n"
            }
        }
        return dump
    }

    /// Scrub known secret substrings from arbitrary text (error bodies, task descriptions, logs).
    public static func scrub(_ text: String, secrets: [String]) -> String {
        var out = text
        for s in secrets where !s.isEmpty { out = out.replacingOccurrences(of: s, with: "<redacted>") }
        return out
    }
}

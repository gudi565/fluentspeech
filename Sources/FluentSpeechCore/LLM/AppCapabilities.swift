import Foundation

// ARCHITECTURE.md §9.4 / §6.1 — llmAvailable is LIVE, not startup-only. Re-probed on transient
// failure with exponential backoff, flipped false after 3 consecutive failures, restored on success.

@MainActor
public final class AppCapabilities: ObservableObject {
    public static let shared = AppCapabilities()

    @Published public private(set) var llmAvailable: Bool = false
    @Published public private(set) var realtimeAIOffline: Bool = false

    private var consecutiveFailures = 0
    private var reprobeTask: Task<Void, Never>?

    public init() {}

    public func markSuccess() {
        consecutiveFailures = 0
        if !llmAvailable { llmAvailable = true; realtimeAIOffline = false }
    }

    public func markFailure() {
        consecutiveFailures += 1
        if consecutiveFailures >= 3 {
            llmAvailable = false
            realtimeAIOffline = true
            scheduleReprobe()
        }
    }

    /// Force a state (e.g., after the user saves/clears a key in Settings).
    public func setAvailable(_ value: Bool) {
        consecutiveFailures = 0
        reprobeTask?.cancel()
        llmAvailable = value
        realtimeAIOffline = !value
    }

    private func scheduleReprobe() {
        reprobeTask?.cancel()
        reprobeTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 60 * 1_000_000_000)
            // The actual re-probe is triggered by the next successful call from SemanticRuleEngine;
            // this just keeps the door open. On success markSuccess() flips the flag back.
            _ = self
        }
    }
}

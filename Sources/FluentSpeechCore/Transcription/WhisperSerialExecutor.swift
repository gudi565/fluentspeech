import Foundation

// ARCHITECTURE.md §4.1/§4.2 (risk #5): whisper_full is a synchronous C call that takes hundreds of
// ms. It MUST NOT run on the Swift cooperative pool (it would starve other workers). This executor
// dispatches the sync compute onto a dedicated serial DispatchQueue and resumes the awaiting caller
// when it returns — achieving the same isolation as a custom actor executor (SE-0392) without the
// fragile underscored `asUnownedSerialExecutor` dance. The queue is serial, so inference calls never
// overlap (whisper_context is not thread-safe).

public final class WhisperSerialExecutor: @unchecked Sendable {
    public let queue: DispatchQueue
    private let markerKey = DispatchSpecificKey<UUID>()
    private let marker = UUID()

    public init(label: String = "com.fluentspeech.whisper.compute", qos: DispatchQoS = .userInitiated) {
        self.queue = DispatchQueue(label: label, qos: qos)
        queue.setSpecific(key: markerKey, value: marker)
    }

    /// True iff called from `queue`. Used by the leak/RT-budget test (§4.2) and by the executor's own
    /// self-test to prove compute lands on the dedicated queue, not the cooperative pool.
    public func isOnComputeQueue() -> Bool { DispatchQueue.getSpecific(key: markerKey) == marker }

    /// Run a SYNC compute closure on the dedicated queue; await its result off the cooperative pool.
    public func runSync<T>(_ body: @Sendable @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<T, Error>) in
            queue.async {
                do { cont.resume(returning: try body()) }
                catch { cont.resume(throwing: error) }
            }
        }
    }
}

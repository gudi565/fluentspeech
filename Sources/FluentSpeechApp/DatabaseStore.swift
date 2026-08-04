import Foundation
import FluentSpeechCore

/// Owns the single app-wide `AppDatabase` actor + the published history list. Opened at launch at
/// ~/Library/Application Support/FluentSpeech/fluentspeech.db. nil-tolerant: the app still runs if the
/// DB can't be opened. All DB calls cross MainActor→actor and are awaited.
@MainActor
final class DatabaseStore: ObservableObject {
    @Published var sessions: [SessionSummary] = []
    @Published private(set) var ready = false
    private(set) var db: AppDatabase?

    init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let dir = support.appendingPathComponent("FluentSpeech", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        do {
            db = try AppDatabase(path: dir.appendingPathComponent("fluentspeech.db").path)
            ready = true
        } catch {
            Diag.log("[db] open failed: \(error)")
        }
    }

    func reload() async {
        guard let db else { return }
        sessions = (try? await db.recentSessions(limit: 200)) ?? []
    }

    func delete(_ id: UUID) async {
        guard let db else { return }
        try? await db.deleteSession(id)
        await reload()
    }
}

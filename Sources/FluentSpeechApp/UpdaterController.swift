import Foundation

// ARCHITECTURE.md §1 — Sparkle 2 auto-update wiring.
//
// This file COMPILES TODAY with no Sparkle dependency (the whole thing is `#if canImport(Sparkle)`).
// Add Sparkle (one SPM line — see Distribution/SPARKLE.md) and this code activates automatically:
// the standard updater controller self-registers on launch and checks SUFeedURL on its schedule.
//
// Why the guard: the Sparkle repo is large and cloning it over a flaky link breaks `swift build`.
// Keeping it opt-in means the package always builds offline; enabling is a one-line, local decision.

#if canImport(Sparkle)
import Sparkle
import AppKit

/// Starts Sparkle's standard updater. Call once from `applicationDidFinishLaunching`.
/// Unsandboxed app → Sparkle's built-in launcher works (no SUEnableInstallerLauncherService XPC needed).
@MainActor
enum UpdaterController {
    private static var controller: SPUStandardUpdaterController?

    static func start() {
        // SPUStandardUpdaterController wires the "Check for Updates…" menu + scheduled checks.
        // Holding a strong reference for the app lifetime keeps it alive.
        if controller == nil {
            controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
        }
    }

    /// Manual "Check for Updates…" entry point (wire to a menu item if you add one).
    static func checkForUpdates() {
        controller?.checkForUpdates(nil)
    }
}
#else
/// No-op stub when Sparkle isn't linked. Keeps call sites compiling.
@MainActor
enum UpdaterController {
    static func start() {}
    static func checkForUpdates() {}
}
#endif

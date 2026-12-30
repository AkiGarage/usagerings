import XCTest
@testable import CodexUsageWidget

@MainActor
final class WidgetFeedR2StoreTests: XCTestCase {
    func testReenableAfterIndependentGeminiFailureDoesNotRestoreItsQuota() async throws {
        let suite = "WidgetFeedR2Store-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = PanelPreferences(defaults: defaults)
        for provider in ProviderID.allCases {
            preferences.setProviderVisible([.codex, .gemini].contains(provider), for: provider)
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("usagerings-widget.csv")
        preferences.claudeWidgetFeedFolder = folder.path
        let service = MultiUsageService(commandRunner: { _ in
            let json = #"[{"provider":"codex","usage":{"primary":{"usedPercent":20,"windowMinutes":300}}}]"#
            return CodexUsageService.CommandResult(terminationStatus: 0, stdout: Data(json.utf8), stderr: Data())
        })
        let store = MultiUsageStore(service: service, snapshotURLs: [], preferences: preferences,
                                    cloudTransport: CloudSnapshotSenderTests.MockTransport())
        preferences.claudeWidgetFeedEnabled = true
        store.refresh()
        try await waitUntil { !store.isRefreshing && FileManager.default.fileExists(atPath: file.path) }
        let initial = try Data(contentsOf: file)
        XCTAssertFalse(String(decoding: initial, as: UTF8.self).contains("gemini,"))
        preferences.claudeWidgetFeedEnabled = false
        var limit = UsageLimit(title: "5h", leftPercent: 96, resetText: "")
        limit.observedAt = Date().addingTimeInterval(-1)
        let gemini = ProviderSection(provider: .gemini, windows: [limit], stats: [], failureText: nil)
        store.applyGemini(gemini)
        store.refresh()
        try await waitUntil { !store.isRefreshing }
        XCTAssertEqual(store.snapshot.sections.first { $0.provider == .gemini }?.windows.first?.leftPercent, 96)
        XCTAssertEqual(try Data(contentsOf: file), initial)

        var stale = gemini
        stale.failureText = "Gemini reading unavailable"
        stale.isStale = true
        store.applyGemini(stale)
        XCTAssertEqual(store.snapshot.sections.first { $0.provider == .gemini }?.isStale, true)
        try FileManager.default.removeItem(at: file)
        preferences.claudeWidgetFeedEnabled = true
        store.refresh(only: [.codex])
        try await waitUntil { !store.isRefreshing && FileManager.default.fileExists(atPath: file.path) }

        let csv = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(csv.contains("codex,session,1,80,,available,"))
        XCTAssertFalse(csv.contains("gemini,session,1,96,,available,"))
    }

    /// The panel alone recovering is not enough: the iPhone only sees this file.
    func testGeminiRecoveryAfterOutageReplacesUnavailableRowInCSVFile() async throws {
        let suite = "WidgetFeedRecovery-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = PanelPreferences(defaults: defaults)
        for provider in ProviderID.allCases {
            preferences.setProviderVisible([.codex, .gemini].contains(provider), for: provider)
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("usagerings-widget.csv")
        preferences.claudeWidgetFeedFolder = folder.path
        preferences.claudeWidgetFeedEnabled = true
        let service = MultiUsageService(commandRunner: { _ in
            let json = #"[{"provider":"codex","usage":{"primary":{"usedPercent":20,"windowMinutes":300}}}]"#
            return CodexUsageService.CommandResult(terminationStatus: 0, stdout: Data(json.utf8), stderr: Data())
        })
        let store = MultiUsageStore(service: service, snapshotURLs: [], preferences: preferences,
                                    cloudTransport: CloudSnapshotSenderTests.MockTransport())
        defer { store.stop() }
        store.refresh()
        try await waitUntil { !store.isRefreshing && FileManager.default.fileExists(atPath: file.path) }

        let reset = Date().addingTimeInterval(3_600)
        func section(_ percent: Double, observedAt: Date) -> ProviderSection {
            var limit = UsageLimit(title: "5h", leftPercent: percent, resetText: "")
            limit.resetAt = reset
            limit.observedAt = observedAt
            return ProviderSection(provider: .gemini, windows: [limit], stats: [], failureText: nil)
        }
        func geminiRows() -> [String] {
            let csv = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
            return csv.split(separator: "\n").map(String.init).filter { $0.hasPrefix("gemini,") }
        }
        let format = ISO8601DateFormatter()
        func available(_ percent: Int, _ observedAt: Date) -> [String] {
            ["gemini,session,1,\(percent),\(format.string(from: reset)),available,\(format.string(from: observedAt)),healthy"]
        }

        let before = Date().addingTimeInterval(-600)
        store.applyGemini(section(96, observedAt: before))
        try await waitUntil { geminiRows() == available(96, before) }

        var outage = section(96, observedAt: before)
        outage.failureText = "Gemini reading unavailable"
        outage.isStale = true
        outage.geminiFeedState = .blocked
        store.applyGemini(outage)
        try await waitUntil { geminiRows().count == 1 && geminiRows()[0].contains(",unavailable,") }

        let after = Date().addingTimeInterval(-1)
        store.applyGemini(section(61, observedAt: after))
        XCTAssertEqual(store.snapshot.sections.first { $0.provider == .gemini }?.windows.first?.leftPercent, 61)
        try? await waitUntil { geminiRows() == available(61, after) }
        XCTAssertEqual(geminiRows(), available(61, after))
    }

    private func waitUntil(_ predicate: () -> Bool) async throws {
        for _ in 0..<100 {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw XCTSkipOrFail()
    }

    private struct XCTSkipOrFail: Error {}
}

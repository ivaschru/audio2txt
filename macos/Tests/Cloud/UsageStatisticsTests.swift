import Foundation
import XCTest
@testable import Audio2TXT

final class UsageStatisticsTests: XCTestCase {
    // Собираем только запрос в памяти, не выполняя сетевую операцию.
    @MainActor func testPreferenceAndDayBoundary() throws {
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let stats = UsageStatistics(defaults: defaults)
        let beforeMidnight = ISO8601DateFormatter().date(from: "2026-12-19T20:59:59Z")!
        let nextDay = beforeMidnight.addingTimeInterval(1)
        XCTAssertTrue(stats.enabled)
        let names = ["active", "transcript_ok", "transcript_error", "dictation_ok", "dictation_error"]
        XCTAssertTrue(UsageStatistics.Event.allCases.map(\.rawValue) == names)
        for event in UsageStatistics.Event.allCases {
            let r = stats.request(for: event, at: beforeMidnight)!
            XCTAssertTrue(r.url?.absoluteString == "https://audio2txt.ru/api/v1/macos/usage")
            XCTAssertTrue(r.httpMethod == "POST" && r.httpBody == Data(event.rawValue.utf8))
            XCTAssertTrue(r.value(forHTTPHeaderField: "Content-Type") == "application/octet-stream")
            XCTAssertTrue(r.value(forHTTPHeaderField: "Cookie") == nil && r.value(forHTTPHeaderField: "Authorization") == nil)
        }
        XCTAssertTrue(stats.request(for: .active, at: beforeMidnight) == nil)
        stats.enabled = false
        let restarted = UsageStatistics(defaults: defaults)
        for event in UsageStatistics.Event.allCases {
            XCTAssertTrue(restarted.request(for: event, at: nextDay) == nil)
        }
        restarted.enabled = true
        XCTAssertTrue(restarted.request(for: .active, at: beforeMidnight) == nil)
        XCTAssertTrue(restarted.request(for: .active, at: nextDay) != nil)
        XCTAssertTrue(restarted.request(for: .active, at: nextDay) == nil)
    }
}

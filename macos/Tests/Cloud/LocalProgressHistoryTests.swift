import Foundation
import XCTest
@testable import Audio2TXT

final class LocalProgressHistoryTests: XCTestCase {
    @MainActor
    func testConcurrentJobsKeepIndependentStageWindowsAndModes() throws {
        let suite = "Audio2TXT.progress.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let first = LocalProgressHistory(speakers: true, defaults: defaults)
        let second = LocalProgressHistory(speakers: true, defaults: defaults)
        let solo = LocalProgressHistory(speakers: false, defaults: defaults)
        // Два задания начались с пустым профилем и завершились в обратном
        // порядке. Участки с наложением нашлись только во втором.
        XCTAssertTrue(first.samples.isEmpty)
        second.append(["speech": 0.04, "voices": 0.03, "overlap": 0.02])
        first.append(["speech": 0.05, "voices": 0.04])
        XCTAssertEqual(second.samples["speech"], [0.04, 0.05])
        XCTAssertTrue(solo.samples.isEmpty)
        solo.append(["speech": 0.08])
        for index in 1...33 {
            first.append(["speech": Double(index), "voices": 0.05])
        }
        XCTAssertEqual(second.samples["speech"], (2...33).map { Double($0) })
        XCTAssertEqual(second.samples["voices"]?.count, 32)
        XCTAssertEqual(second.samples["overlap"], [0.02])
        XCTAssertEqual(solo.samples, ["speech": [0.08]])
    }
}

import XCTest
@testable import OuraApp

final class NapTests: XCTestCase {

    func testSummaryDecodesNapsAndSleepScoreNapCredit() throws {
        let json = """
        {
          "tz": 0,
          "nights": [
            {
              "wake_ymd": "2026-02-17",
              "start": "00:00",
              "end": "06:00",
              "in_bed_h": 6.0,
              "sleep_score": {
                "score": 84,
                "grade": "B",
                "nap_min": 42,
                "nap_bonus_pts": 7,
                "components": [
                  { "key": "duration", "score": 78, "grade": "B", "weight": 0.30 }
                ]
              }
            }
          ],
          "naps": [
            {
              "id": "auto:2026-02-17:1771336800",
              "wake_ymd": "2026-02-17",
              "start_unix": 1771336800,
              "end_unix": 1771339500,
              "start": "14:00",
              "end": "14:45",
              "duration_min": 45,
              "asleep_min": 42,
              "source": "daytime_auto",
              "status": "confirmed",
              "confidence_pct": 85,
              "confidence_tier": "high",
              "hr_avg": 54,
              "hr_min": 51,
              "hrv_ms": 60,
              "staged": false,
              "signals": ["Still for 45 min", "HR dropped 18 bpm below daytime baseline"]
            },
            {
              "id": "auto:2026-02-18:1771423200",
              "wake_ymd": "2026-02-18",
              "start_unix": 1771423200,
              "end_unix": 1771425000,
              "start": "14:00",
              "end": "14:30",
              "duration_min": 30,
              "asleep_min": 27,
              "source": "daytime_auto",
              "status": "pending",
              "estimated_sleep_score_delta": 5
            },
            {
              "id": "auto:2026-02-17:1771347600",
              "wake_ymd": "2026-02-17",
              "start_unix": 1771347600,
              "end_unix": 1771349400,
              "start": "17:00",
              "end": "17:30",
              "duration_min": 30,
              "asleep_min": 27,
              "source": "daytime_auto",
              "status": "dismissed"
            }
          ]
        }
        """.data(using: .utf8)!

        let summary = try JSONDecoder().decode(Summary.self, from: json)
        XCTAssertEqual(summary.naps.count, 3)
        XCTAssertEqual(summary.naps(forDay: "2026-02-17").count, 1)
        XCTAssertEqual(summary.confirmedNapMinutes(forDay: "2026-02-17"), 42)
        XCTAssertEqual(summary.pendingNaps.count, 1)
        XCTAssertEqual(summary.pendingNaps.first?.estimated_sleep_score_delta, 5)
        XCTAssertEqual(summary.nights.first?.sleep_score?.nap_min, 42)
        XCTAssertEqual(summary.nights.first?.sleep_score?.nap_bonus_pts, 7)
        XCTAssertTrue(summary.days.contains("2026-02-18"))
    }

    func testSummaryBackwardCompatibleWithoutNapsKey() throws {
        let json = #"{"tz":0,"nights":[]}"#.data(using: .utf8)!
        let summary = try JSONDecoder().decode(Summary.self, from: json)
        XCTAssertTrue(summary.naps.isEmpty)
        XCTAssertTrue(summary.pendingNaps.isEmpty)
    }

    func testNapDecisionStoreConfirmDismissResetRoundTrip() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("NapDecisionStoreTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbPath = dir.appendingPathComponent("oura.db").path

        let nap = NapRow(
            id: "auto:2026-02-17:1771336800",
            wake_ymd: "2026-02-17",
            start_unix: 1771336800,
            end_unix: 1771339500,
            start: "14:00",
            end: "14:45",
            duration_min: 45,
            asleep_min: 42,
            source: "daytime_auto",
            status: "pending"
        )

        try NapDecisionStore.confirm(nap, dbPath: dbPath)
        var loaded = NapDecisionStore.load(dbPath: dbPath)
        XCTAssertEqual(loaded[nap.id]?.status, "confirmed")
        XCTAssertEqual(loaded[nap.id]?.start_unix, nap.start_unix)

        try NapDecisionStore.dismiss(nap, dbPath: dbPath)
        loaded = NapDecisionStore.load(dbPath: dbPath)
        XCTAssertEqual(loaded[nap.id]?.status, "dismissed")

        try NapDecisionStore.reset(id: nap.id, dbPath: dbPath)
        loaded = NapDecisionStore.load(dbPath: dbPath)
        XCTAssertNil(loaded[nap.id])
    }

    func testNapDurationTextFormatting() {
        XCTAssertEqual(napDurationText(45), "45m")
        XCTAssertEqual(napDurationText(60), "1h")
        XCTAssertEqual(napDurationText(75), "1h 15m")
    }
}

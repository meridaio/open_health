import XCTest
@testable import OuraApp

final class CloudImportTests: XCTestCase {
    func testDecodesCloudImportedNightActivityAndSummaryStatus() throws {
        let json = """
        {
          "tz": 0,
          "cloud_import": {
            "has_data": true,
            "sleep_sessions": 42,
            "activity_days": 40,
            "readiness_days": 40,
            "spo2_days": 30,
            "stress_days": 20,
            "hr_samples": 12000,
            "date_range": { "start": "2025-01-01", "end": "2025-02-12" },
            "last_imported_unix": 1767271600,
            "last_source_name": "oura_export.zip",
            "formats": ["membership_hub_csv"]
          },
          "nights": [
            {
              "date": "Wed 02-11",
              "ymd": "2025-02-11",
              "wake_ymd": "2025-02-12",
              "start_unix": 1739314800,
              "end_unix": 1739343600,
              "start": "23:00",
              "end": "07:00",
              "in_bed_h": 8.0,
              "hrv_ms": 62,
              "rhr": 49,
              "source": "oura_cloud",
              "staging_source": "oura_cloud",
              "temp_deviation_c": 0.12,
              "stages_5min": [4, 1, 2, 3, 2],
              "stages_full": [4, 1, 2, 3, 2]
            }
          ],
          "activity_daily": {
            "2025-02-10": {
              "steps": 8800,
              "active_kcal": 430,
              "total_kcal": 2230,
              "distance_m": 6700,
              "source": "oura_cloud"
            }
          }
        }
        """

        let summary = try JSONDecoder().decode(Summary.self, from: Data(json.utf8))
        XCTAssertEqual(summary.cloudImport?.has_data, true)
        XCTAssertEqual(summary.cloudImport?.sleep_sessions, 42)
        XCTAssertEqual(summary.cloudImport?.date_range?.start, "2025-01-01")
        XCTAssertEqual(summary.cloudImport?.date_range?.end, "2025-02-12")
        XCTAssertEqual(summary.cloudImport?.last_source_name, "oura_export.zip")

        let night = try XCTUnwrap(summary.nights.first)
        XCTAssertTrue(night.isCloudImported)
        XCTAssertFalse(night.canEditBedtime)
        XCTAssertEqual(night.temp_deviation_c, 0.12)
        XCTAssertTrue(Sleep.isOuraStaging(night.staging_source))
        XCTAssertTrue(Sleep.isFinalStaging(night.staging_source))

        let act = try XCTUnwrap(summary.activity_daily["2025-02-10"])
        XCTAssertTrue(act.isCloudImported)
        // Days without a 96-bin MET profile (e.g. Trends CSV) still appear in Summary.days.
        XCTAssertTrue(summary.days.contains("2025-02-10"))
        XCTAssertTrue(summary.days.contains("2025-02-12"))
    }

    func testNativeFFIImportStatusSummaryAndClearRoundTrip() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cloud-import-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbURL = dir.appendingPathComponent("oura.db")
        let exportURL = dir.appendingPathComponent("api_v2.json")
        let payload = """
        {
          "sleep": [{
            "id": "ios-test-1",
            "day": "2026-03-15",
            "type": "long_sleep",
            "bedtime_start": "2026-03-14T23:00:00Z",
            "bedtime_end": "2026-03-15T07:00:00Z",
            "total_sleep_duration": 27000,
            "average_hrv": 58,
            "lowest_heart_rate": 51,
            "sleep_phase_5_min": "441111222233332222"
          }],
          "daily_activity": [{
            "day": "2026-03-15",
            "steps": 9100,
            "active_calories": 460
          }]
        }
        """
        try Data(payload.utf8).write(to: exportURL)

        let before = CloudHistoryStore.loadStatus(dbPath: dbURL.path)
        XCTAssertFalse(before.has_data)

        let report = try CloudHistoryStore.importFromPickedURL(exportURL, dbPath: dbURL.path)
        XCTAssertTrue(report.ok)
        XCTAssertEqual(report.sleep_sessions, 1)
        XCTAssertEqual(report.activity_days, 1)

        let after = CloudHistoryStore.loadStatus(dbPath: dbURL.path)
        XCTAssertTrue(after.has_data)
        XCTAssertEqual(after.sleep_sessions, 1)

        let sumRaw = summaryJson(dbPath: dbURL.path, tzOffset: 0)
        let summary = try JSONDecoder().decode(Summary.self, from: Data(sumRaw.utf8))
        XCTAssertNil(summary.error)
        XCTAssertEqual(summary.nights.count, 1)
        XCTAssertEqual(summary.nights.first?.isCloudImported, true)
        XCTAssertEqual(summary.cloudImport?.has_data, true)

        let removed = try CloudHistoryStore.clear(dbPath: dbURL.path)
        XCTAssertTrue(removed)
        XCTAssertFalse(CloudHistoryStore.loadStatus(dbPath: dbURL.path).has_data)
    }
}

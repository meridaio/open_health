import XCTest
@testable import OuraApp

final class TagsTests: XCTestCase {
    func testLegacySummaryWithoutTagsDecodesCleanly() throws {
        let json = """
        {"digest": "Recovering well.", "nights": []}
        """
        let summary = try JSONDecoder().decode(Summary.self, from: Data(json.utf8))
        XCTAssertNil(summary.tags)
        XCTAssertTrue(summary.tagEntries(forDay: "2026-12-30").isEmpty)
        XCTAssertEqual(summary.journalNote(forDay: "2026-12-30"), "")
    }

    func testFullTagsImpactsAndExperimentsRoundTripThroughJSON() throws {
        let payload = """
        {
          "tz": 0,
          "tags": {
            "entries_by_day": {
              "2026-12-20": [
                {
                  "id": "t_1",
                  "day": "2026-12-20",
                  "timestamp_unix": 1797793200,
                  "tag": "late_meal",
                  "label": "Late meal",
                  "note": "Dinner at 21:30"
                }
              ]
            },
            "notes_by_day": {
              "2026-12-20": "Travel day"
            },
            "catalog": [
              {"slug": "late_meal", "label": "Late meal", "builtin": true, "count": 4},
              {"slug": "herbal_tea", "label": "Herbal tea", "builtin": false, "count": 1}
            ],
            "impacts": [
              {
                "tag": "late_meal",
                "label": "Late meal",
                "tagged_days": 5,
                "min_samples": 3,
                "sufficient_data": true,
                "metrics": [
                  {
                    "key": "rhr_bpm",
                    "label": "Lowest HR",
                    "unit": "bpm",
                    "alignment": "next_night",
                    "higher_is_better": false,
                    "n": 5,
                    "baseline_n": 14,
                    "min_samples": 3,
                    "tagged_mean": 55.2,
                    "baseline_mean": 51.0,
                    "mean_delta": 4.2,
                    "median_delta": 4.0,
                    "p_value": 0.041,
                    "cohens_d": 1.12,
                    "confidence": "medium",
                    "direction": "worse"
                  }
                ]
              }
            ],
            "experiments": [
              {
                "id": "e_1",
                "name": "No late meals",
                "tag": "late_meal",
                "tag_label": "Late meal",
                "start_day": "2026-12-10",
                "end_day": "2026-12-23",
                "baseline_days": 14,
                "note": "Finish dinner by 19:00",
                "status": "active",
                "elapsed_days": 7,
                "total_days": 14,
                "tagged_days_in_window": 2,
                "metrics": [
                  {
                    "key": "hrv_ms",
                    "label": "HRV",
                    "unit": "ms",
                    "alignment": "next_night",
                    "higher_is_better": true,
                    "baseline_n": 14,
                    "baseline_mean": 54.0,
                    "intervention_n": 7,
                    "intervention_mean": 61.5,
                    "delta": 7.5,
                    "direction": "better"
                  }
                ]
              }
            ],
            "baseline_window_days": 60,
            "min_samples": 3
          }
        }
        """
        let summary = try JSONDecoder().decode(Summary.self, from: Data(payload.utf8))
        let tags = try XCTUnwrap(summary.tags)
        XCTAssertEqual(tags.baseline_window_days, 60)
        XCTAssertEqual(tags.min_samples, 3)
        XCTAssertEqual(summary.tagEntries(forDay: "2026-12-20").count, 1)
        XCTAssertEqual(summary.tagEntries(forDay: "2026-12-20").first?.note, "Dinner at 21:30")
        XCTAssertEqual(summary.journalNote(forDay: "2026-12-20"), "Travel day")
        XCTAssertTrue(summary.days.contains("2026-12-20"))
        XCTAssertEqual(tags.catalog.count, 2)
        XCTAssertEqual(tags.impacts.first?.metrics.first?.confidence, "medium")
        XCTAssertEqual(tags.experiments.first?.status, "active")

        let reencoded = try JSONEncoder().encode(summary)
        let decodedAgain = try JSONDecoder().decode(Summary.self, from: reencoded)
        XCTAssertEqual(decodedAgain.tags, tags)
    }

    func testTagsFormatHelpers() {
        XCTAssertEqual(TagsFormat.signedDelta(4.2, unit: "bpm", decimals: 1), "+4.2 bpm")
        XCTAssertEqual(TagsFormat.signedDelta(-3.0, unit: "%", decimals: 1), "-3.0%")
        XCTAssertEqual(TagsFormat.signedDelta(25.0, unit: "min", decimals: 0), "+25 min")
        XCTAssertEqual(TagsFormat.signedDelta(nil, unit: "ms", decimals: 1), "–")
        XCTAssertEqual(TagsFormat.decimals(forMetricKey: "skin_temp_c"), 2)
        XCTAssertEqual(TagsFormat.decimals(forMetricKey: "daytime_stress_min"), 0)
        XCTAssertEqual(TagsFormat.decimals(forMetricKey: "hrv_ms"), 1)
        XCTAssertEqual(TagsFormat.clockString(unix: 1_797_793_200, tzHours: 0), "19:00")
        XCTAssertNil(TagsFormat.clockString(unix: nil, tzHours: 0))
        XCTAssertEqual(TagsFormat.confidenceLabel("high"), "High")
        XCTAssertEqual(TagsFormat.confidenceLabel("medium"), "Medium")
        XCTAssertEqual(TagsFormat.confidenceLabel("low"), "Low")
        XCTAssertEqual(TagsFormat.confidenceLabel("insufficient"), "Building")
        XCTAssertEqual(TagsFormat.progressFraction(elapsed: 7, total: 14), 0.5, accuracy: 1e-9)
        XCTAssertEqual(TagsFormat.progressFraction(elapsed: 20, total: 14), 1.0, accuracy: 1e-9)
        XCTAssertEqual(TagsFormat.progressFraction(elapsed: 0, total: 0), 0.0, accuracy: 1e-9)
    }
}

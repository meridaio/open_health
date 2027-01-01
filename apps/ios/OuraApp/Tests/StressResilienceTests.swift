import XCTest
@testable import OuraApp

final class StressResilienceTests: XCTestCase {
    func testLegacySummaryWithoutStressOrResilienceDecodesCleanly() throws {
        let legacyJSON = """
        {"digest": "Recovering well.", "nights": []}
        """
        let summary = try JSONDecoder().decode(Summary.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(summary.stress)
        XCTAssertNil(summary.resilience)
        XCTAssertEqual(summary.digest, "Recovering well.")
    }

    func testFullStressAndResilienceRoundTripThroughJSON() throws {
        let payload = """
        {
          "tz": 0,
          "stress": {
            "has_daytime_data": true,
            "baseline_hrv_ms": 48,
            "night_baseline_hrv_ms": 58,
            "baseline_source": "daytime_median",
            "daily": {
              "2026-09-19": {
                "date": "2026-09-19",
                "stressed_min": 35,
                "engaged_min": 80,
                "relaxed_min": 95,
                "restored_min": 60,
                "valid_samples": 54,
                "rejected_active_samples": 8,
                "mean_hrv_ms": 50,
                "baseline_hrv_ms": 48,
                "baseline_source": "daytime_median",
                "source": "hrv_event",
                "status": "balanced",
                "samples": [
                  [1789812000, 82.5, 3],
                  [1789812300, 61.0, 2],
                  [1789819500, 18.0, 0]
                ]
              }
            }
          },
          "resilience": {
            "available": true,
            "provisional": false,
            "status": "ready",
            "date": "2026-09-19",
            "score": 84,
            "grade": "B",
            "level": "Strong",
            "window_days": 14,
            "min_days": 5,
            "days_with_data": 12,
            "daytime": {
              "score": 80,
              "grade": "B",
              "valid_days": 9,
              "avg_stressed_min": 35,
              "avg_restored_min": 60,
              "note": "Avg 35 min stressed and 60 min restored over 9 days"
            },
            "nighttime": {
              "score": 87,
              "grade": "A",
              "valid_nights": 12,
              "avg_hrv_ms": 58,
              "avg_rhr_bpm": 51,
              "avg_sleep_score": 86,
              "note": "HRV 58 ms (baseline 55), resting HR 51 bpm (baseline 52) over 12 nights"
            },
            "explanation": "Strong capacity to absorb daily strain.",
            "trend": [
              {"date": "2026-09-18", "score": 82, "grade": "B", "level": "Strong", "daytime_score": 78, "nighttime_score": 85},
              {"date": "2026-09-19", "score": 84, "grade": "B", "level": "Strong", "daytime_score": 80, "nighttime_score": 87}
            ]
          }
        }
        """
        let summary = try JSONDecoder().decode(Summary.self, from: Data(payload.utf8))
        let stress = try XCTUnwrap(summary.stress)
        XCTAssertTrue(stress.has_daytime_data)
        let day = try XCTUnwrap(stress.daily["2026-09-19"])
        XCTAssertEqual(day.stressed_min, 35)
        XCTAssertEqual(day.restored_min, 60)
        XCTAssertEqual(day.totalMinutes, 270)
        XCTAssertEqual(day.samples.count, 3)

        let resilience = try XCTUnwrap(summary.resilience)
        XCTAssertTrue(resilience.available)
        XCTAssertFalse(resilience.provisional)
        XCTAssertEqual(resilience.level, "Strong")
        XCTAssertEqual(resilience.grade, "B")
        XCTAssertEqual(resilience.daytime?.valid_days, 9)
        XCTAssertEqual(resilience.nighttime?.valid_nights, 12)
        XCTAssertEqual(resilience.trend.count, 2)

        // Cached summaries survive encode/decode round-trip intact
        let reencoded = try JSONEncoder().encode(summary)
        let decodedAgain = try JSONDecoder().decode(Summary.self, from: reencoded)
        XCTAssertEqual(decodedAgain.stress, stress)
        XCTAssertEqual(decodedAgain.resilience, resilience)
    }

    func testBuildingBaselineResilienceDecodesGracefully() throws {
        let buildingJSON = """
        {
          "resilience": {
            "available": false,
            "provisional": false,
            "status": "building",
            "date": "2026-09-15",
            "score": null,
            "grade": null,
            "level": null,
            "window_days": 14,
            "min_days": 5,
            "days_with_data": 2,
            "daytime": null,
            "nighttime": null,
            "explanation": "Building your baseline (2 of 5 nights recorded in the past 14 days).",
            "trend": []
          }
        }
        """
        let summary = try JSONDecoder().decode(Summary.self, from: Data(buildingJSON.utf8))
        let res = try XCTUnwrap(summary.resilience)
        XCTAssertFalse(res.available)
        XCTAssertEqual(res.status, "building")
        XCTAssertEqual(res.days_with_data, 2)
        XCTAssertNil(res.score)
        XCTAssertTrue(res.trend.isEmpty)
    }

    func testStressTimelineSplitsGapsAndScrubsAccurately() {
        // 2026-09-19 10:00:00 UTC = 1789812000; 10:05 = +300; 12:05 = +7500 (2h gap)
        let day = StressDay(
            date: "2026-09-19",
            stressed_min: 5,
            engaged_min: 5,
            relaxed_min: 0,
            restored_min: 5,
            valid_samples: 3,
            status: "balanced",
            samples: [
                [1_789_812_000, 82.0, 3],
                [1_789_812_300, 62.0, 2],
                [1_789_819_500, 18.0, 0],
            ]
        )
        let timeline = StressTimeline(day: day, tzHours: 0)
        XCTAssertEqual(timeline.points.count, 3)
        XCTAssertEqual(timeline.segments().count, 2, "2-hour gap must split into two contiguous segments")
        XCTAssertEqual(timeline.segments()[0].count, 2)
        XCTAssertEqual(timeline.segments()[1].count, 1)

        // Scrub near 10:00 (startHour=9, endHour=14 -> fraction 0.2 = 10:00)
        let nearFirst = timeline.reading(atFraction: (10.0 - timeline.startHour) / (timeline.endHour - timeline.startHour))
        XCTAssertEqual(nearFirst.zone, .stressed)
        XCTAssertEqual(nearFirst.intensity, 82.0)
        XCTAssertEqual(nearFirst.clock, "10:00")

        // Scrub inside the 2-hour gap (11:00 -> > 0.35 h away from both 10:05 and 12:05)
        let inGap = timeline.reading(atFraction: (11.0 - timeline.startHour) / (timeline.endHour - timeline.startHour))
        XCTAssertNil(inGap.zone)
        XCTAssertNil(inGap.intensity)
    }

    func testStressDurationFormatting() {
        XCTAssertEqual(StressDuration.format(0), "0 min")
        XCTAssertEqual(StressDuration.format(45), "45 min")
        XCTAssertEqual(StressDuration.format(60), "1 h")
        XCTAssertEqual(StressDuration.format(95), "1 h 35 min")
        XCTAssertEqual(StressDuration.compact(95), "1h 35m")
        XCTAssertEqual(StressDuration.compact(30), "30m")
    }
}

import XCTest
@testable import OuraApp

final class CircadianAndRestModeTests: XCTestCase {
    func testLegacySummaryWithoutRestModeOrCircadianDecodesCleanly() throws {
        let legacyJSON = """
        {"digest": "Steady week.", "nights": []}
        """
        let summary = try JSONDecoder().decode(Summary.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(summary.restMode)
        XCTAssertNil(summary.circadian)
        XCTAssertEqual(summary.digest, "Steady week.")
    }

    func testRestModeAndPausedReadinessStatsRoundTrip() throws {
        let json = """
        {
          "rest_mode": {
            "active": true,
            "reference_day": "2026-12-30",
            "current": {
              "id": "rest-1",
              "start_day": "2026-12-29",
              "end_day": null,
              "reason": "sick",
              "note": "Mild fever"
            },
            "history": [
              {
                "id": "rest-1",
                "start_day": "2026-12-29",
                "end_day": null,
                "reason": "sick",
                "note": "Mild fever"
              },
              {
                "id": "rest-0",
                "start_day": "2026-11-10",
                "end_day": "2026-11-14",
                "reason": "travel",
                "note": null
              }
            ],
            "suggest_rest_mode": false,
            "suggestion_reason": null,
            "excluded_days_count": 2
          },
          "readiness": [
            {
              "date": "2026-12-30",
              "score": 78,
              "grade": "B",
              "rest_mode": true,
              "rest_reason": "sick",
              "stats": [
                {"key": "sleep", "score": 82, "grade": "B", "note": "Last night's sleep score", "paused": false},
                {"key": "activity", "score": null, "grade": null, "note": "Paused during Rest Mode (Sick)", "paused": true},
                {"key": "fitness", "score": null, "grade": null, "note": "Paused during Rest Mode (Sick)", "paused": true}
              ]
            }
          ]
        }
        """
        let summary = try JSONDecoder().decode(Summary.self, from: Data(json.utf8))
        let rm = try XCTUnwrap(summary.restMode)
        XCTAssertTrue(rm.active)
        XCTAssertEqual(rm.current?.reasonLabel, "Sick")
        XCTAssertTrue(rm.current?.isOngoing == true)
        XCTAssertEqual(rm.history.count, 2)
        XCTAssertEqual(rm.history[1].reasonLabel, "Travel")
        XCTAssertFalse(rm.history[1].isOngoing)

        let day = try XCTUnwrap(summary.readiness.last)
        XCTAssertTrue(day.isRestMode)
        XCTAssertTrue(day.explanation.contains("Rest Mode (Sick)"))
        let act = try XCTUnwrap(day.stat("activity"))
        XCTAssertTrue(act.isPaused)
        XCTAssertEqual(act.spoken, "Paused during Rest Mode")
        XCTAssertEqual(act.missing, "Paused during Rest Mode (Sick)")

        let reencoded = try JSONDecoder().decode(Summary.self, from: JSONEncoder().encode(summary))
        XCTAssertEqual(reencoded.restMode, rm)
    }

    func testFullCircadianSummaryDecodesAndFormatsHelpers() throws {
        let json = """
        {
          "circadian": {
            "available": true,
            "window_days": 14,
            "nights_count": 10,
            "sri": {
              "available": true,
              "score": 89,
              "grade": "A",
              "pairs": 9,
              "min_pairs": 5,
              "resolution_min": 5,
              "history": [
                {"date": "2026-12-29", "score": 87, "grade": "A", "pairs": 8},
                {"date": "2026-12-30", "score": 89, "grade": "A", "pairs": 9}
              ]
            },
            "consistency": {
              "available": true,
              "midpoint_hm": "03:15",
              "midpoint_min": 195,
              "bedtime_mean_hm": "23:15",
              "bedtime_sd_min": 22,
              "wake_mean_hm": "07:15",
              "wake_sd_min": 20,
              "weekday_midpoint_hm": "03:00",
              "weekend_midpoint_hm": "03:45",
              "weekday_count": 7,
              "weekend_count": 3,
              "social_jetlag_min": 45,
              "social_jetlag_abs_min": 45
            },
            "temp_nadir": {
              "available": true,
              "median_hm": "04:20",
              "median_min": 260,
              "drift_min": -15,
              "valid_nights": 8,
              "min_nights": 3,
              "note": "Circadian phase proxy from smoothed nocturnal skin temperature (sleep_temp_event).",
              "history": [
                {"date": "2026-12-29", "hm": "04:30", "minute_of_day": 270, "temp_c": 34.5},
                {"date": "2026-12-30", "hm": "04:15", "minute_of_day": 255, "temp_c": 34.4}
              ]
            },
            "bedtime_window": {
              "available": true,
              "start_hm": "22:35",
              "end_hm": "23:20",
              "center_hm": "22:55",
              "target_wake_hm": "06:55",
              "sleep_need_h": 8.0,
              "debt_shift_min": 20,
              "reason": "Anchored to your 03:15 midpoint and 8h sleep need, shifted 20 min earlier to ease 3h 0m sleep debt."
            },
            "schedule": [
              {
                "date": "2026-12-29",
                "start_hm": "23:05",
                "end_hm": "07:05",
                "start_hour": 23.08,
                "end_hour": 31.08,
                "midpoint_hm": "03:05",
                "duration_h": 8.0,
                "is_weekend": false,
                "is_rest_day": false
              },
              {
                "date": "2026-12-30",
                "start_hm": "00:30",
                "end_hm": "09:00",
                "start_hour": 24.5,
                "end_hour": 33.0,
                "midpoint_hm": "04:45",
                "duration_h": 8.5,
                "is_weekend": true,
                "is_rest_day": false
              }
            ]
          }
        }
        """
        let summary = try JSONDecoder().decode(Summary.self, from: Data(json.utf8))
        let circ = try XCTUnwrap(summary.circadian)
        XCTAssertTrue(circ.available)
        XCTAssertEqual(circ.sri.score, 89)
        XCTAssertEqual(circ.sri.grade, "A")
        XCTAssertEqual(circ.consistency.social_jetlag_min, 45)
        XCTAssertEqual(circ.temp_nadir.median_hm, "04:20")
        XCTAssertEqual(circ.temp_nadir.drift_min, -15)
        XCTAssertEqual(circ.bedtime_window.start_hm, "22:35")
        XCTAssertEqual(circ.bedtime_window.debt_shift_min, 20)
        XCTAssertEqual(circ.schedule.count, 2)

        XCTAssertEqual(CircadianSummary.signedMinutesText(45), "+45 min")
        XCTAssertEqual(CircadianSummary.signedMinutesText(-15), "−15 min")
        XCTAssertEqual(CircadianSummary.signedMinutesText(0), "0 min")
        XCTAssertEqual(CircadianSummary.signedMinutesText(nil), "–")
        XCTAssertEqual(CircadianSummary.clockLabel(forUnwrappedHour: 24.0), "00:00")
        XCTAssertEqual(CircadianSummary.clockLabel(forUnwrappedHour: 32.0), "08:00")
        XCTAssertEqual(circ.scheduleAxis.minHour, 20.0)
        XCTAssertEqual(circ.scheduleAxis.maxHour, 34.0)

        let reencoded = try JSONDecoder().decode(Summary.self, from: JSONEncoder().encode(summary))
        XCTAssertEqual(reencoded.circadian, circ)
    }

    func testUnavailableCircadianDecodesGracefully() throws {
        let json = """
        {
          "circadian": {
            "available": false,
            "sri": {"available": false, "score": null, "grade": null, "pairs": 2, "min_pairs": 5},
            "consistency": {"available": false},
            "temp_nadir": {"available": false, "valid_nights": 1, "min_nights": 3},
            "bedtime_window": {"available": false, "sleep_need_h": 8.0, "debt_shift_min": 0},
            "schedule": []
          }
        }
        """
        let summary = try JSONDecoder().decode(Summary.self, from: Data(json.utf8))
        let circ = try XCTUnwrap(summary.circadian)
        XCTAssertFalse(circ.available)
        XCTAssertFalse(circ.sri.available)
        XCTAssertEqual(circ.sri.pairs, 2)
        XCTAssertNil(circ.sri.score)
        XCTAssertFalse(circ.temp_nadir.available)
        XCTAssertTrue(circ.schedule.isEmpty)
    }
}

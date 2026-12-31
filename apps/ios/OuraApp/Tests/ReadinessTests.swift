import XCTest
import CoreLocation
@testable import OuraApp

final class ReadinessTests: XCTestCase {
    func testDayFollowsLocalSunriseAndSunset() throws {
        // New York, 30 Dec 2026: sunrise 7:20, sunset 16:38 (Eastern).
        let place = CLLocationCoordinate2D(latitude: 40.7, longitude: -74.0)
        let parse = ISO8601DateFormatter()
        for (time, day) in [("07:10", false), ("07:30", true), ("12:00", true), ("16:30", true), ("16:50", false), ("23:00", false)] {
            let date = try XCTUnwrap(parse.date(from: "2026-12-30T\(time):00-05:00"))
            XCTAssertEqual(Sky.isDaytime(date, place: place), day, time)
        }
    }

    func testDayWithoutAPlaceIsSevenToSeven() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let parse = ISO8601DateFormatter()
        for (time, day) in [("06:59", false), ("07:00", true), ("18:59", true), ("19:00", false)] {
            let date = try XCTUnwrap(parse.date(from: "2026-12-30T\(time):00-05:00"))
            XCTAssertEqual(Sky.isDaytime(date, place: nil, calendar: calendar), day, time)
        }
    }

    func testReadinessDecodesAndMissingStatsExplainThemselves() throws {
        let json = """
        {"readiness": [{"date": "2026-12-30", "score": 88, "grade": "A", "stats": [
          {"key": "sleep", "score": 90, "grade": "A", "note": "Last night's sleep score"},
          {"key": "fitness", "score": null, "grade": null, "note": null}]}]}
        """
        let summary = try JSONDecoder().decode(Summary.self, from: Data(json.utf8))
        let day = try XCTUnwrap(summary.readiness.last)
        XCTAssertEqual(day.grade, "A")
        XCTAssertEqual(day.stat("sleep")?.score, 90)
        XCTAssertEqual(day.stat("fitness")?.missing, "Needs a week of nights and days with the ring on")
        // The cached summary survives a round trip, and one saved before grades existed still opens.
        let again = try JSONDecoder().decode(Summary.self, from: JSONEncoder().encode(summary))
        XCTAssertEqual(again.readiness.count, 1)
        XCTAssertTrue(try JSONDecoder().decode(Summary.self, from: Data("{}".utf8)).readiness.isEmpty)
    }
}

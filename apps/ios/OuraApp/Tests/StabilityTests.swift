import XCTest
@testable import OuraApp

final class StabilityTests: XCTestCase {
    func testUnknownStagesStayUnknownAndDoNotProduceSleepMetrics() {
        let stages = Array(repeating: 0, count: 480) + Array(repeating: 2, count: 480)
        let smoothed = Sleep.smooth(stages, 5)
        XCTAssertEqual(Array(smoothed.prefix(480)), Array(repeating: 0, count: 480))
        XCTAssertNil(Sleep.metrics(smoothed, inBedS: 8 * 3600))
        XCTAssertEqual(Sleep.metrics(Array(repeating: 4, count: 120) + Array(repeating: 2, count: 840),
                                    inBedS: 8 * 3600)?.solMin, 60)
    }

    func testNightUsesFullStagesAndExactDurationInsteadOfRoundedPreview() throws {
        let data = Data(#"{"stages":[4,2],"stages_full":[4,1,2,3],"start_unix":100,"end_unix":220,"in_bed_h":0.1}"#.utf8)
        let night = try JSONDecoder().decode(NightRow.self, from: data)
        XCTAssertEqual(night.hypnogram, [4, 1, 2, 3])
        XCTAssertEqual(night.durationS, 120)
    }

    func testAnalysisDeadlineCancelsTheRun() {
        let run = AnalysisRun(timeout: -1)
        XCTAssertTrue(run.isCancelled)
    }

    func testOperationFailureSummaryKeepsCauseBeforeStackTrace() {
        let cause = "2026-09-09 error [summary] day=2026-07-06 failed: index out of range"
        let trace = (0..<24).map { "frame #\($0): OuraApp" }.joined(separator: "\n")
        let preview = DiagStore.incidentPreview("[diag] omitted 2 queued records\n" + cause + "\n" + trace,
                                                kind: "operation-failure")
        XCTAssertTrue(preview.hasPrefix(cause))
        XCTAssertFalse(preview.contains("frame #23"))
        XCTAssertEqual(DiagStore.incidentPreview("", kind: "operation-failure"), "")
    }

    func testLeftoverSessionIsNotACrash() {
        XCTAssertEqual(DiagStore.classify("[summary] complete"), "interrupted-session-cause-unknown")
        XCTAssertEqual(DiagStore.classify("[lifecycle] state=background"), "backgrounded-session")
        XCTAssertEqual(DiagStore.classify("[lifecycle] state=background\n[lifecycle] state=active"), "interrupted-session-cause-unknown")
        XCTAssertEqual(DiagStore.classify("[lifecycle] state=background\n*** CRASH ***\nsignal=11"), "confirmed-crash")
    }

    func testRotationIsBoundedAndDetailedExportIncludesNewestRecord() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DiagStore(directory: directory, segmentLimit: 2048, totalLimit: 8192)
        for i in 0..<100 {
            store.append("record=\(i) " + String(repeating: "x", count: 512))
            store.flush()
        }
        let text = store.exportAll()
        XCTAssertTrue(text.contains("record=99"))
        XCTAssertFalse(text.contains("record=0 "))
        let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.fileSizeKey])!
        var bytes = 0
        for case let url as URL in enumerator { bytes += (try url.resourceValues(forKeys: [.fileSizeKey])).fileSize ?? 0 }
        XCTAssertLessThanOrEqual(bytes, 10240) // total limit plus the currently filling segment
    }

    func testCancelledRunStaysCancelled() {
        let run = AnalysisRun()
        XCTAssertFalse(run.isCancelled)
        run.cancel()
        XCTAssertTrue(run.isCancelled)
    }

    func testWorkGateSerializesOwners() async {
        let gate = WorkGate()
        actor Counter {
            var active = 0
            var peak = 0
            func enter() { active += 1; peak = max(peak, active) }
            func leave() { active -= 1 }
        }
        let counter = Counter()
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<20 {
                group.addTask {
                    await gate.acquire()
                    await counter.enter()
                    await Task.yield()
                    await counter.leave()
                    await gate.release()
                }
            }
        }
        let peak = await counter.peak
        XCTAssertEqual(peak, 1)
    }

    func testRawDataChartThinsLongSeriesButKeepsExtremes() {
        let values: [Double] = (0..<10_000).map { Double($0 % 100) } + [500, -500]
        let event = RawData.Event(name: "x", tag: 1, ringTimestamp: 0, capturedUnix: 0, unix: 1_000,
                                  bodyLen: 0, decoded: ["v": values])
        let points = RawData.points([event], field: "v")
        XCTAssertLessThanOrEqual(points.count, 2_000)
        XCTAssertEqual(points.map(\.v).max(), 500)
        XCTAssertEqual(points.map(\.v).min(), -500)
        XCTAssertEqual(points.map(\.t), points.map(\.t).sorted())
        XCTAssertEqual(RawData.points([event], field: "v", maxPoints: 20_000).count, values.count)
    }

    func testWakeDateComesFromTheSharedBrainWhenPresent() {
        var night = NightRow(ymd: "2026-09-10", start_ds: 1, end_ds: 2, start: "07:11", end: "15:33")
        XCTAssertEqual(Summary().wakeYmd(night), "2026-09-10")   // legacy heuristic: no midnight crossing
        night.wake_ymd = "2026-09-11"
        XCTAssertEqual(Summary().wakeYmd(night), "2026-09-11")
    }

    func testTimestampedSignalsPreserveDelayedStartGapsAndStageAutonomicParity() throws {
        let startUnix: Int64 = 1_791_068_400
        let endUnix: Int64 = startUnix + 8 * 3600 // 28,800s night
        let firstOffset = 47.23 * 60.0 // 2833.8s after bedtime
        let rawHR: [[Double]] = [
            [Double(startUnix) + firstOffset, 60],
            [Double(startUnix) + firstOffset + 300, 62],
            // >15m missing interval (> laneGapSeconds), followed by another 5m pair
            [Double(startUnix) + 6 * 3600, 50],
            [Double(startUnix) + 6 * 3600 + 300, 52],
        ]
        let samples = try XCTUnwrap(Sleep.timedSamples(rawHR, startUnix: startUnix, endUnix: endUnix))
        XCTAssertEqual(samples.count, 4)
        // First sample is at 47.23 min (~0.0984 of the night), never at bedtime (0.0).
        XCTAssertEqual(samples[0].fraction, firstOffset / 28_800.0, accuracy: 1e-6)
        XCTAssertGreaterThan(samples[0].fraction, 0.09)
        // Scrubbing at bedtime (f = 0) or in the middle of the 45m gap returns nil.
        XCTAssertNil(Sleep.sampleAt(fraction: 0.0, in: samples, durationSeconds: 28_800))
        XCTAssertNil(Sleep.sampleAt(fraction: 0.4, in: samples, durationSeconds: 28_800))
        XCTAssertEqual(Sleep.sampleAt(fraction: samples[0].fraction, in: samples, durationSeconds: 28_800), 60)
        // Contiguous segments split across the >15m gap.
        let segments = Sleep.contiguousSegments(samples)
        XCTAssertEqual(segments.count, 2)
        XCTAssertEqual(segments[0].map(\.value), [60, 62])
        XCTAssertEqual(segments[1].map(\.value), [50, 52])

        // Stage-specific averages assign samples by actual timestamp:
        // First half (0..<4h): Light (2); second half (4..<8h): REM (3).
        // Under index-fraction (0, 1/3, 2/3, 1), sample[2] at 6h sits at 2/3 (REM),
        // but if 4 samples all occurred in the second half (e.g. after a 4h gap), index-fraction
        // would falsely assign the first two to Light (2). Timestamped autonomic assigns all to REM (3).
        let stages = [2, 2, 3, 3]
        let lateHR: [[Double]] = [
            [Double(startUnix) + 5 * 3600, 50],
            [Double(startUnix) + 5.5 * 3600, 52],
            [Double(startUnix) + 6.5 * 3600, 54],
            [Double(startUnix) + 7.5 * 3600, 56],
        ]
        let lateHRV: [[Double]] = [
            [Double(startUnix) + 5 * 3600, 70],
            [Double(startUnix) + 5.5 * 3600, 74],
            [Double(startUnix) + 6.5 * 3600, 78],
            [Double(startUnix) + 7.5 * 3600, 82],
        ]
        var night = NightRow(start_unix: startUnix, end_unix: endUnix)
        night.series = NightSeries(hr: [50, 52, 54, 56], hrv: [70, 74, 78, 82])
        night.series_t = NightTimedSeries(hr: lateHR, hrv: lateHRV)
        let auto = Sleep.autonomic(night: night, stages: stages)
        XCTAssertNil(auto.hrLight)
        XCTAssertNil(auto.hrvLight)
        XCTAssertEqual(auto.hrRem, 53)
        XCTAssertEqual(auto.hrvRem, 76)
    }

    func testBedtimeOverridesRoundTrip() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("oura-bedtime-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let dbPath = tmpDir.appendingPathComponent("oura.db").path
        try BedtimeOverrideStore.set(startHM: "23:45", endHM: "08:15", forNightKey: "2026-10-05", dbPath: dbPath)
        let loaded = BedtimeOverrideStore.load(dbPath: dbPath)
        XCTAssertEqual(loaded["2026-10-05"]?.start, "23:45")
        XCTAssertEqual(loaded["2026-10-05"]?.end, "08:15")
        try BedtimeOverrideStore.clear(forNightKey: "2026-10-05", dbPath: dbPath)
        XCTAssertNil(BedtimeOverrideStore.load(dbPath: dbPath)["2026-10-05"])
    }

    func testSummaryDecodesRustArrayAndLegacyDictUndatedReasons() throws {
        let rustFormatJSON = """
        {
          "device": {
            "total_events": 14957
          },
          "clock": {
            "warnings": [],
            "undated_reasons": [
              {
                "reason": "unanchored_boot",
                "count": 12,
                "span_h": 1.5,
                "recoverable": true,
                "message": "Waiting for time anchor"
              }
            ]
          },
          "nights": []
        }
        """.data(using: .utf8)!
        let decodedRust = try JSONDecoder().decode(Summary.self, from: rustFormatJSON)
        XCTAssertEqual(decodedRust.device?.total_events, 14957)
        XCTAssertEqual(decodedRust.clock?.undated_reasons?["unanchored_boot"], 12)
        XCTAssertEqual(decodedRust.clock?.undated_reason_entries.first?.recoverable, true)

        let legacyFormatJSON = """
        {
          "device": {
            "total_events": 500
          },
          "clock": {
            "undated_reasons": {
              "ambiguous_reboot_stall": 4
            }
          },
          "nights": []
        }
        """.data(using: .utf8)!
        let decodedLegacy = try JSONDecoder().decode(Summary.self, from: legacyFormatJSON)
        XCTAssertEqual(decodedLegacy.clock?.undated_reasons?["ambiguous_reboot_stall"], 4)
        XCTAssertEqual(decodedLegacy.clock?.undated_reason_entries.first?.reason, "ambiguous_reboot_stall")
    }

    func testSyncIndicatorSpinStateAndRotation() {
        XCTAssertTrue(SyncIndicatorButton.shouldSpin(busy: true, reduceMotion: false))
        XCTAssertFalse(SyncIndicatorButton.shouldSpin(busy: false, reduceMotion: false))
        XCTAssertFalse(SyncIndicatorButton.shouldSpin(busy: true, reduceMotion: true))
        XCTAssertFalse(SyncIndicatorButton.shouldSpin(busy: false, reduceMotion: true))

        let start = Date(timeIntervalSinceReferenceDate: 1_000)
        XCTAssertEqual(SyncIndicatorButton.rotationDegrees(since: start, at: start), 0, accuracy: 1e-6)
        XCTAssertEqual(SyncIndicatorButton.rotationDegrees(since: start, at: start.addingTimeInterval(0.4)), 90, accuracy: 1e-6)
        XCTAssertEqual(SyncIndicatorButton.rotationDegrees(since: start, at: start.addingTimeInterval(0.8)), 180, accuracy: 1e-6)
        XCTAssertEqual(SyncIndicatorButton.rotationDegrees(since: start, at: start.addingTimeInterval(1.6)), 0, accuracy: 1e-6)
        XCTAssertEqual(SyncIndicatorButton.rotationDegrees(since: start, at: start.addingTimeInterval(2.0)), 90, accuracy: 1e-6)
        XCTAssertEqual(SyncIndicatorButton.rotationDegrees(since: start, at: start.addingTimeInterval(-0.4)), 270, accuracy: 1e-6)
        XCTAssertEqual(SyncIndicatorButton.rotationDegrees(since: start, at: start.addingTimeInterval(0.4), period: 0), 0, accuracy: 1e-6)
    }
}

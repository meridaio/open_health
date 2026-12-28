package md.thomas.openoura.data

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import java.time.LocalTime

/**
 * The day-pairing rule is duplicated across all three clients (web `wakeYmd()` in
 * app.js, iOS `Summary.wakeYmd` in Models.swift, and here). docs/clients.md calls it
 * out as something that MUST stay identical, so it gets tests.
 */
class DayPairingTest {

    private fun night(
        ymd: String?,
        start: String?,
        end: String?,
        inBedH: Double? = null,
        date: String? = null,
    ) = NightRow(date = date, ymd = ymd, start = start, end = end, inBedH = inBedH)

    @Test
    fun `night crossing midnight is labelled by the morning it ends`() {
        val s = Summary(nights = listOf(night("2026-03-01", "23:10", "07:05")))
        // onset 2026-03-01 evening, wake 2026-03-02 morning
        assertEquals("2026-03-02", s.wakeYmd(s.nights[0]))
    }

    @Test
    fun `night entirely within one day keeps its onset date`() {
        val s = Summary(nights = listOf(night("2026-03-01", "01:10", "08:40")))
        // end > start, so no midnight crossing
        assertEquals("2026-03-01", s.wakeYmd(s.nights[0]))
    }

    @Test
    fun `month and year boundaries roll over correctly`() {
        val s = Summary(
            nights = listOf(
                night("2026-01-31", "23:30", "06:30"),
                night("2025-12-31", "22:45", "07:15"),
                night("2024-02-28", "23:50", "06:00"), // leap year
            )
        )
        assertEquals("2026-02-01", s.wakeYmd(s.nights[0]))
        assertEquals("2026-01-01", s.wakeYmd(s.nights[1]))
        assertEquals("2024-02-29", s.wakeYmd(s.nights[2]))
    }

    @Test
    fun `a night without ymd has no wake date`() {
        val s = Summary(nights = listOf(night(null, "23:00", "07:00")))
        assertNull(s.wakeYmd(s.nights[0]))
    }

    @Test
    fun `missing start or end falls back to the onset date`() {
        val s = Summary(nights = listOf(night("2026-03-01", null, "07:05")))
        assertEquals("2026-03-01", s.wakeYmd(s.nights[0]))
    }

    @Test
    fun `the longest in-bed night wins over a same-morning nap`() {
        val s = Summary(
            nights = listOf(
                night("2026-03-02", "05:30", "06:10", inBedH = 0.7),  // early-morning nap
                night("2026-03-01", "23:10", "07:05", inBedH = 7.9),  // the real sleep
            )
        )
        val picked = s.nightForDay("2026-03-02")
        assertEquals(7.9, picked?.inBedH!!, 1e-9)
    }

    @Test
    fun `legacy nights without ymd match on the MM-DD suffix`() {
        // Older rows carry no `ymd`, so the wake-date filter finds nothing and the
        // fallback matches the last five characters of the day key against `date`.
        val s = Summary(nights = listOf(night(null, null, null, date = "2026-03-02")))
        assertEquals("2026-03-02", s.nightForDay("2026-03-02")?.date)
        // a date that does not end in MM-DD is correctly not matched
        val other = Summary(nights = listOf(night(null, null, null, date = "2026-03-02 23:10")))
        assertNull(other.nightForDay("2026-03-02"))
    }

    @Test
    fun `days unions activity dates with night wake dates, newest first`() {
        val s = Summary(
            nights = listOf(night("2026-03-01", "23:10", "07:05", inBedH = 7.9)),
            activityProfile = mapOf(
                "2026-03-02" to listOf(1.0, 2.0),
                "2026-02-28" to listOf(1.0, 2.0),
            ),
        )
        // the night's wake date (03-02) coincides with an activity day, so no duplicate
        assertEquals(listOf("2026-03-02", "2026-02-28"), s.days)
    }

    @Test
    fun `nightlySeries keeps one value per wake date, preferring the longest night`() {
        val s = Summary(
            nights = listOf(
                night("2026-03-02", "05:30", "06:10", inBedH = 0.7).copy(hrvMs = 20.0),
                night("2026-03-01", "23:10", "07:05", inBedH = 7.9).copy(hrvMs = 55.0),
                night("2026-02-28", "23:00", "06:30", inBedH = 7.5).copy(hrvMs = 48.0),
            )
        )
        val series = s.nightlySeries { it.hrvMs }
        // oldest first, one point per wake date, nap discarded in favour of the real sleep
        assertEquals(listOf("2026-03-01", "2026-03-02"), series.map { it.date })
        assertEquals(48.0, series[0].value, 1e-9)
        assertEquals(55.0, series[1].value, 1e-9)
    }

    @Test
    fun `non-finite vitals are dropped from the series`() {
        val s = Summary(
            nights = listOf(
                night("2026-03-01", "23:10", "07:05", inBedH = 7.9).copy(hrvMs = Double.NaN),
                night("2026-02-28", "23:00", "06:30", inBedH = 7.5).copy(hrvMs = 48.0),
            )
        )
        assertEquals(listOf("2026-03-01"), s.nightlySeries { it.hrvMs }.map { it.date })
    }

    @Test
    fun `workoutsOn filters by day and by the isWorkout threshold`() {
        val s = Summary(
            workouts = listOf(
                WorkoutSession("2026-03-02T10:00", "2026-03-02T10:40", 40, "walk", 0.9),
                WorkoutSession("2026-03-02T14:00", "2026-03-02T14:20", 20, "idle", 0.2),
                WorkoutSession("2026-03-01T10:00", "2026-03-01T10:40", 40, "run", 1.0),
            )
        )
        val day = s.workoutsOn("2026-03-02")
        assertEquals(1, day.size)
        assertEquals("walk", day[0].label)
    }

    @Test
    fun `activity now marker tracks today and open post-midnight waking windows`() {
        assertNull(dayNowFraction("2026-12-26", "2026-12-27", LocalTime.of(16, 5)))
        assertNull(dayNowFraction("2026-12-28", "2026-12-27", LocalTime.of(16, 5)))
        assertEquals(0.0f, dayNowFraction("2026-12-27", "2026-12-27", LocalTime.of(0, 0))!!, 1e-6f)
        assertEquals(0.5f, dayNowFraction("2026-12-27", "2026-12-27", LocalTime.of(12, 0))!!, 1e-6f)
        assertEquals((16 * 60 + 5) / 1440f, dayNowFraction("2026-12-27", "2026-12-27", LocalTime.of(16, 5))!!, 1e-6f)

        val summary = Summary(
            nights = listOf(night("2026-12-26", "23:00", "07:00", inBedH = 8.0))
        )
        val midDay = summary.wakingActivityTimeline("2026-12-27", "2026-12-27", LocalTime.of(16, 5))
        assertEquals(16.0 + 5.0 / 60.0, midDay.nowHour!!, 1e-9)

        val pastBed = summary.wakingActivityTimeline("2026-12-27", "2026-12-27", LocalTime.of(23, 30))
        assertEquals(23.5, pastBed.nowHour!!, 1e-9)
        assertEquals(23.5, pastBed.endHour, 1e-9)

        assertNull(summary.wakingActivityTimeline("2026-12-27", "2026-12-27", LocalTime.of(5, 30)).nowHour)
        assertNull(summary.wakingActivityTimeline("2026-12-26", "2026-12-27", LocalTime.of(16, 5)).nowHour)

        val lateOwl = Summary(
            nights = listOf(night("2026-12-25", "01:00", "08:00", inBedH = 7.0))
        )
        val openAfterMidnight = lateOwl.wakingActivityTimeline("2026-12-26", "2026-12-27", LocalTime.of(0, 30))
        assertEquals(24.5, openAfterMidnight.nowHour!!, 1e-9)
        assertEquals(25.0, openAfterMidnight.endHour, 1e-9)

        val afterMidnightPastEnd = lateOwl.wakingActivityTimeline("2026-12-26", "2026-12-27", LocalTime.of(9, 0))
        assertNull(afterMidnightPastEnd.nowHour)
        assertEquals(25.0, afterMidnightPastEnd.endHour, 1e-9)

        val closedAfterMidnight = Summary(
            nights = listOf(
                night("2026-12-26", "01:00", "08:00", inBedH = 7.0),
                night("2026-12-25", "01:00", "08:00", inBedH = 7.0),
            )
        )
        assertNull(closedAfterMidnight.wakingActivityTimeline("2026-12-26", "2026-12-27", LocalTime.of(0, 30)).nowHour)
    }

    @Test
    fun `activity timeline scrub reading resolves exact clock and bucket met`() {
        val nowDay = "2026-12-27"
        val nowTime = LocalTime.of(16, 5)
        val profileToday = List(96) { it / 10.0 }
        val profileNext = List(96) { 10.0 + it }

        // Past day (2026-12-26, nowHour == null): full waking day has recorded MET values.
        val pastSummary = Summary(
            nights = listOf(night("2026-12-25", "23:00", "07:00", inBedH = 8.0)),
            activityProfile = mapOf("2026-12-26" to profileToday, "2026-12-27" to profileNext),
        )
        val pastTimeline = pastSummary.wakingActivityTimeline("2026-12-26", nowDay, nowTime)
        assertNull(pastTimeline.nowHour)

        val start = pastTimeline.readingAtFraction(0.0)
        assertEquals("07:00", start.clock)
        assertEquals(2.8, start.met!!, 1e-9)

        val mid = pastTimeline.readingAtFraction(0.5)
        assertEquals("15:00", mid.clock)
        assertEquals(6.0, mid.met!!, 1e-9)

        val exact = pastTimeline.readingAtFraction(2.53 / 16.0)
        assertEquals("09:32", exact.clock)
        assertEquals(3.8, exact.met!!, 1e-9)

        val end = pastTimeline.readingAtFraction(1.0)
        assertEquals("23:00", end.clock)
        assertEquals(9.2, end.met!!, 1e-9)

        assertEquals(start, pastTimeline.readingAtFraction(-0.25))
        assertEquals(end, pastTimeline.readingAtFraction(1.25))
        assertEquals(start, pastTimeline.readingAtFraction(Double.NaN))

        // Today (2026-12-27, nowHour == 16:05): before now has MET; past now returns clock only (null MET).
        val todaySummary = Summary(
            nights = listOf(night("2026-12-26", "23:00", "07:00", inBedH = 8.0)),
            activityProfile = mapOf("2026-12-27" to profileToday, "2026-12-28" to profileNext),
        )
        val todayTimeline = todaySummary.wakingActivityTimeline("2026-12-27", nowDay, nowTime)
        val beforeNow = todayTimeline.readingAtFraction(0.5)
        assertEquals("15:00", beforeNow.clock)
        assertEquals(6.0, beforeNow.met!!, 1e-9)
        val afterNow = todayTimeline.readingAtFraction(1.0)
        assertEquals("23:00", afterNow.clock)
        assertNull(afterNow.met)

        val lateWithNext = Summary(
            nights = listOf(night("2026-12-25", "01:00", "08:00", inBedH = 7.0)),
            activityProfile = mapOf("2026-12-26" to profileToday, "2026-12-27" to profileNext),
        )
        val lateTimelineWithNext = lateWithNext.wakingActivityTimeline("2026-12-26", nowDay, nowTime)
        assertEquals(25.0, lateTimelineWithNext.endHour, 1e-9)
        val afterMidnight = lateTimelineWithNext.readingAtFraction(
            (24.5 - lateTimelineWithNext.startHour) / (lateTimelineWithNext.endHour - lateTimelineWithNext.startHour)
        )
        assertEquals("00:30", afterMidnight.clock)
        assertEquals(12.0, afterMidnight.met!!, 1e-9)

        val lateWithoutNext = Summary(
            nights = listOf(night("2026-12-25", "01:00", "08:00", inBedH = 7.0)),
            activityProfile = mapOf("2026-12-26" to profileToday),
        )
        val lateTimelineWithoutNext = lateWithoutNext.wakingActivityTimeline("2026-12-26", nowDay, nowTime)
        val afterMidnightMissing = lateTimelineWithoutNext.readingAtFraction(1.0)
        assertEquals("01:00", afterMidnightMissing.clock)
        assertNull(afterMidnightMissing.met)

        val emptyTimeline = WakingActivityTimeline(
            startHour = 7.0,
            endHour = 23.0,
            points = emptyList(),
            startCaption = "wake 07:00",
            endCaption = "bed 23:00",
        )
        val emptyMid = emptyTimeline.readingAtFraction(0.5)
        assertEquals("15:00", emptyMid.clock)
        assertNull(emptyMid.met)
    }
}

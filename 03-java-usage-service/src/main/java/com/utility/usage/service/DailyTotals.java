package com.utility.usage.service;

import com.utility.usage.events.ReadingsStored;
import java.math.BigDecimal;
import java.time.LocalDate;
import java.time.OffsetDateTime;
import java.time.ZoneId;
import java.util.List;
import java.util.Map;
import java.util.TreeMap;

/**
 * Pure rules, no database and no Spring: which local day each reading belongs to, and when a total "crosses".
 * Kept apart so that unit tests can check every boundary in milliseconds (DailyTotalsTest).
 */
public final class DailyTotals {

    /** What one event adds to one day: kWh and number of readings. */
    public record DayAmount(BigDecimal kwh, int readings) {
        DayAmount plus(BigDecimal moreKwh) {
            return new DayAmount(kwh.add(moreKwh), readings + 1);
        }
    }

    private DailyTotals() {                     // static methods only
    }

    /**
     * Adds up an event's readings per local day. The day is the reading's moment seen on the zone's calendar:
     * 2026-11-25T18:29:59Z is 23:59:59 on 25 November in India, 2026-11-25T18:30:00Z is 00:00 on the 26th.
     * A TreeMap keeps the days in date order, so totals are always applied, and alerts written, oldest day first.
     */
    public static Map<LocalDate, DayAmount> byLocalDay(List<ReadingsStored.Reading> readings, ZoneId zone) {
        Map<LocalDate, DayAmount> days = new TreeMap<>();
        for (ReadingsStored.Reading reading : readings) {
            // OffsetDateTime.parse accepts the contract's form (Z, or an offset) with or without fractions of a second.
            LocalDate day = OffsetDateTime.parse(reading.timestamp()).atZoneSameInstant(zone).toLocalDate();
            days.merge(day, new DayAmount(reading.kwhValue(), 1),                  // first reading of that day
                    (sofar, one) -> sofar.plus(one.kwh()));                         // or one more
        }
        return days;
    }

    /**
     * The crossing rule: true only for the change that takes a total from below the threshold to at or above it.
     * A total that was already at or above it does not cross again, so each meter raises at most one alert a day.
     */
    public static boolean crossed(BigDecimal before, BigDecimal after, BigDecimal threshold) {
        return before.compareTo(threshold) < 0 && after.compareTo(threshold) >= 0;   // compareTo: 10.0 equals 10.000
    }
}

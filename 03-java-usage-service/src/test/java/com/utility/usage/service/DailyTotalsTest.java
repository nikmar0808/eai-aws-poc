package com.utility.usage.service;

import static org.assertj.core.api.Assertions.assertThat;

import com.utility.usage.events.ReadingsStored.Reading;
import java.math.BigDecimal;
import java.time.LocalDate;
import java.time.ZoneId;
import java.util.List;
import java.util.Map;
import org.junit.jupiter.api.Test;

/**
 * Unit tests of the two pure rules: which India day a reading belongs to, and when a total crosses the threshold.
 * No Spring, no database, no Kafka: plain JUnit 6 and AssertJ, so they run in milliseconds and pin the boundaries
 * exactly. The listener and database tests then only need to show that the rules are wired in.
 */
class DailyTotalsTest {

    private static final ZoneId INDIA = ZoneId.of("Asia/Kolkata");          // UTC+05:30, no daylight saving

    private static Reading reading(String timestamp, String kwh) {
        return new Reading(timestamp, new BigDecimal(kwh), 230.0);
    }

    @Test
    void readings_on_both_sides_of_india_midnight_go_to_two_days() {
        // 18:29:59 UTC is 23:59:59 in India; 18:30:00 UTC is midnight, the next India day.
        Map<LocalDate, DailyTotals.DayAmount> days = DailyTotals.byLocalDay(List.of(
                reading("2026-11-25T18:29:59Z", "1.5"),
                reading("2026-11-25T18:30:00Z", "2.0")), INDIA);
        assertThat(days).containsOnlyKeys(LocalDate.of(2026, 11, 25), LocalDate.of(2026, 11, 26));
        assertThat(days.get(LocalDate.of(2026, 11, 25)).kwh()).isEqualByComparingTo("1.5");
        assertThat(days.get(LocalDate.of(2026, 11, 26)).kwh()).isEqualByComparingTo("2.0");
    }

    @Test
    void the_utc_day_is_not_the_india_day() {
        // 20:00 UTC on the 25th is 01:30 on the 26th in India: a UTC-day total would put it on the wrong day.
        assertThat(DailyTotals.byLocalDay(List.of(reading("2026-11-25T20:00:00Z", "1.0")), INDIA))
                .containsOnlyKeys(LocalDate.of(2026, 11, 26));
    }

    @Test
    void readings_of_one_day_are_added_up_exactly_and_counted() {
        Map<LocalDate, DailyTotals.DayAmount> days = DailyTotals.byLocalDay(List.of(
                reading("2026-11-25T00:00:00Z", "0.1"),
                reading("2026-11-25T00:15:00Z", "0.2"),
                reading("2026-11-25T00:30:00.123456Z", "0.3")), INDIA);       // fractions of a second are accepted
        DailyTotals.DayAmount day = days.get(LocalDate.of(2026, 11, 25));
        assertThat(day.kwh()).isEqualByComparingTo("0.6");                   // BigDecimal: exactly 0.6, not 0.6000000000000001
        assertThat(day.readings()).isEqualTo(3);
    }

    @Test
    void an_offset_other_than_z_is_read_correctly() {
        // The contract says UTC, but a reader that honours the offset cannot be fooled by one: 23:30+05:30 is 18:00Z.
        assertThat(DailyTotals.byLocalDay(List.of(reading("2026-11-25T23:30:00+05:30", "1.0")), INDIA))
                .containsOnlyKeys(LocalDate.of(2026, 11, 25));
    }

    @Test
    void the_rule_fires_when_the_total_goes_from_below_to_at_or_above() {
        BigDecimal threshold = new BigDecimal("10.0");
        assertThat(DailyTotals.crossed(new BigDecimal("9.5"), new BigDecimal("10.4"), threshold)).isTrue();
        assertThat(DailyTotals.crossed(new BigDecimal("9.5"), new BigDecimal("10.000"), threshold)).isTrue();  // exactly at it
        assertThat(DailyTotals.crossed(new BigDecimal("0"), new BigDecimal("25"), threshold)).isTrue();        // one big jump
    }

    @Test
    void the_rule_does_not_fire_below_the_line_or_once_above_it() {
        BigDecimal threshold = new BigDecimal("10.0");
        assertThat(DailyTotals.crossed(new BigDecimal("8.0"), new BigDecimal("9.9"), threshold)).isFalse();    // still below
        assertThat(DailyTotals.crossed(new BigDecimal("10.0"), new BigDecimal("11.0"), threshold)).isFalse();  // was already at it
        assertThat(DailyTotals.crossed(new BigDecimal("12.0"), new BigDecimal("13.0"), threshold)).isFalse();  // a later event
    }
}

package com.utility.usage.service;

import static org.assertj.core.api.Assertions.assertThat;

import com.utility.usage.TestEvents;
import com.utility.usage.TestcontainersConfiguration;
import com.utility.usage.events.EventJson;
import com.utility.usage.events.ReadingsStored;
import java.math.BigDecimal;
import java.time.LocalDate;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import java.util.concurrent.Callable;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.context.annotation.Import;
import org.springframework.jdbc.core.simple.JdbcClient;

/**
 * The consumer's transaction against a real PostgreSQL (Testcontainers), with Flyway's real migrations, calling the
 * service directly: no Kafka timing involved, so each test can say exactly which event is applied when.
 * These are the failure points of lesson A10: repeats, the crossing, a later event above the line, two days in one
 * event, two crossings at the same moment, and a failure half-way through.
 *
 * <p>The default threshold applies: 10.0 kWh. Every test uses its own new meter ID, so the tests share one database
 * (and one Spring context with the listener test) without seeing each other's rows.
 */
@SpringBootTest
@Import(TestcontainersConfiguration.class)
class UsageServiceTest {

    private static final LocalDate DAY = LocalDate.of(2026, 11, 25);          // 2026-11-25T00:00Z is 05:30 that day in India

    @Autowired UsageService service;
    @Autowired EventJson json;
    @Autowired JdbcClient jdbc;

    /** An event with a given event_id (for repeats). A separate name: two String... overloads would be ambiguous. */
    private ReadingsStored eventWithId(String eventId, String meter, String... timestampAndKwh) {
        return json.readReadingsStored(TestEvents.readingsStoredWithId(eventId, meter, timestampAndKwh));
    }

    /** An event with a new event_id. */
    private ReadingsStored event(String meter, String... timestampAndKwh) {
        return eventWithId(UUID.randomUUID().toString(), meter, timestampAndKwh);
    }

    private BigDecimal total(String meter, LocalDate day) {
        return jdbc.sql("SELECT total_kwh FROM meter_daily_usage WHERE meter_id = :m AND usage_date = :d")
                .param("m", meter).param("d", day).query(BigDecimal.class).single();
    }

    private List<Map<String, Object>> alerts(String meter) {
        return jdbc.sql("SELECT aggregatetype, aggregateid, type, payload::text AS payload FROM outbox WHERE aggregateid = :m")
                .param("m", meter).query().listOfRows();
    }

    @Test
    void the_migrations_created_the_three_tables() {
        List<String> tables = jdbc.sql("SELECT table_name FROM information_schema.tables WHERE table_schema = 'public' "
                + "AND table_name IN ('meter_daily_usage', 'processed_event', 'outbox') ORDER BY table_name")
                .query(String.class).list();
        assertThat(tables).containsExactly("meter_daily_usage", "outbox", "processed_event");
    }

    @Test
    void an_event_below_the_threshold_adds_to_the_day_and_writes_no_alert() {
        String meter = TestEvents.newMeter("MTR-S-");
        UsageService.Outcome outcome = service.apply(event(meter, "2026-11-25T00:00:00Z", "1.5", "2026-11-25T00:15:00Z", "1.2"));
        assertThat(outcome.applied()).isTrue();
        assertThat(total(meter, DAY)).isEqualByComparingTo("2.7");
        assertThat(alerts(meter)).isEmpty();
    }

    @Test
    void the_same_event_twice_is_applied_once() {
        String meter = TestEvents.newMeter("MTR-S-");
        String eventId = UUID.randomUUID().toString();
        assertThat(service.apply(eventWithId(eventId, meter, "2026-11-25T00:00:00Z", "4.0")).applied()).isTrue();
        assertThat(service.apply(eventWithId(eventId, meter, "2026-11-25T00:00:00Z", "4.0")).applied()).isFalse();   // a redelivery
        assertThat(total(meter, DAY)).isEqualByComparingTo("4.0");             // not 8.0
        assertThat(jdbc.sql("SELECT count(*) FROM processed_event WHERE event_id = :id").param("id", UUID.fromString(eventId))
                .query(Integer.class).single()).isEqualTo(1);
    }

    @Test
    void crossing_the_threshold_writes_exactly_one_alert_naming_its_cause() {
        String meter = TestEvents.newMeter("MTR-S-");
        service.apply(event(meter, "2026-11-25T00:00:00Z", "6.0"));            // 6.0: below
        String crossing = UUID.randomUUID().toString();
        UsageService.Outcome outcome = service.apply(eventWithId(crossing, meter, "2026-11-25T01:00:00Z", "4.4"));   // 10.4: crosses
        assertThat(outcome.alertDays()).containsExactly(DAY);

        List<Map<String, Object>> rows = alerts(meter);
        assertThat(rows).hasSize(1);
        Map<String, Object> row = rows.get(0);
        assertThat(row.get("aggregatetype")).isEqualTo("usage-alerts");        // the topic
        assertThat(row.get("aggregateid")).isEqualTo(meter);                   // the key
        assertThat(row.get("type")).isEqualTo("UsageThresholdExceeded");       // the header type
        assertThat((String) row.get("payload"))
                .contains("\"caused_by_event_id\": \"" + crossing + "\"")      // jsonb::text writes ": " between key and value
                .contains("\"total_kwh\": 10.4")
                .contains("\"threshold_kwh\": 10.0")
                .contains("\"usage_date\": \"2026-11-25\"");
    }

    @Test
    void a_later_event_above_the_line_and_a_repeat_of_the_crossing_write_no_second_alert() {
        String meter = TestEvents.newMeter("MTR-S-");
        String crossing = UUID.randomUUID().toString();
        service.apply(eventWithId(crossing, meter, "2026-11-25T00:00:00Z", "12.0"));  // 0 -> 12.0: crosses in one jump
        service.apply(event(meter, "2026-11-25T01:00:00Z", "1.0"));             // 12.0 -> 13.0: already above
        service.apply(eventWithId(crossing, meter, "2026-11-25T00:00:00Z", "12.0"));  // the crossing event again: skipped
        assertThat(total(meter, DAY)).isEqualByComparingTo("13.0");
        assertThat(alerts(meter)).hasSize(1);
    }

    @Test
    void an_event_spanning_india_midnight_updates_two_days_and_checks_each() {
        String meter = TestEvents.newMeter("MTR-S-");
        // 18:15Z is 23:45 on the 25th in India; 18:30Z is 00:00 on the 26th. 11.0 on the 26th crosses; 3.0 does not.
        UsageService.Outcome outcome = service.apply(event(meter, "2026-11-25T18:15:00Z", "3.0", "2026-11-25T18:30:00Z", "11.0"));
        assertThat(total(meter, DAY)).isEqualByComparingTo("3.0");
        assertThat(total(meter, DAY.plusDays(1))).isEqualByComparingTo("11.0");
        assertThat(outcome.alertDays()).containsExactly(DAY.plusDays(1));
        assertThat(alerts(meter)).hasSize(1);
    }

    @Test
    void two_events_crossing_at_the_same_moment_write_one_alert() throws Exception {
        String meter = TestEvents.newMeter("MTR-S-");
        service.apply(event(meter, "2026-11-25T00:00:00Z", "8.0"));            // 8.0: two more events of 3.0 each follow
        ReadingsStored a = event(meter, "2026-11-25T01:00:00Z", "3.0");
        ReadingsStored b = event(meter, "2026-11-25T02:00:00Z", "3.0");
        // Two threads released together, each in its own transaction. A read-then-write check would let both see 8.0
        // and both write an alert. The upsert's row lock makes the second wait and see 11.0 instead.
        CountDownLatch start = new CountDownLatch(1);
        ExecutorService pool = Executors.newFixedThreadPool(2);
        try {
            Callable<UsageService.Outcome> applyA = () -> { start.await(); return service.apply(a); };
            Callable<UsageService.Outcome> applyB = () -> { start.await(); return service.apply(b); };
            Future<UsageService.Outcome> fa = pool.submit(applyA);
            Future<UsageService.Outcome> fb = pool.submit(applyB);
            start.countDown();                                                 // release both threads at once
            int alertsWritten = fa.get().alertDays().size() + fb.get().alertDays().size();
            assertThat(alertsWritten).isEqualTo(1);
        } finally {
            pool.shutdownNow();
        }
        assertThat(total(meter, DAY)).isEqualByComparingTo("14.0");
        assertThat(alerts(meter)).hasSize(1);
    }

    @Test
    void a_failure_half_way_through_leaves_nothing_behind() {
        String meter = TestEvents.newMeter("MTR-S-");
        String eventId = UUID.randomUUID().toString();
        // Two India days. The first (25th, 12.0 kWh) is applied in full: processed_event row, total, and an alert in
        // the outbox, because 12.0 crosses. The second (26th, -5.0 kWh) breaks the table's CHECK (total_kwh >= 0),
        // a stand-in for any failure after part of the work is done. The contract forbids such a reading; the test
        // builds the record directly to get past the reader.
        ReadingsStored broken = new ReadingsStored(eventId, "2026-11-25T04:30:12Z", meter, "SOUTH-01", List.of(
                new ReadingsStored.Reading("2026-11-25T00:00:00Z", new BigDecimal("12.0"), 230.0),
                new ReadingsStored.Reading("2026-11-25T20:00:00Z", new BigDecimal("-5.0"), 230.0)));
        boolean failed = false;
        try {
            service.apply(broken);
        } catch (RuntimeException expected) {
            failed = true;                                                     // a DataIntegrityViolationException
        }
        assertThat(failed).isTrue();
        // The rollback took back all three writes of the first day, not only the failing statement.
        assertThat(jdbc.sql("SELECT count(*) FROM meter_daily_usage WHERE meter_id = :m").param("m", meter)
                .query(Integer.class).single()).isZero();
        assertThat(jdbc.sql("SELECT count(*) FROM processed_event WHERE event_id = :id").param("id", UUID.fromString(eventId))
                .query(Integer.class).single()).isZero();                      // so a fixed copy can still be applied
        assertThat(alerts(meter)).isEmpty();
    }
}

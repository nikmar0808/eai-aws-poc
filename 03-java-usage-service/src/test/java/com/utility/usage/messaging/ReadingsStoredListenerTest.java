package com.utility.usage.messaging;

import static org.assertj.core.api.Assertions.assertThat;
import static org.awaitility.Awaitility.await;

import com.utility.usage.TestEvents;
import com.utility.usage.TestcontainersConfiguration;
import com.utility.usage.events.Topics;
import java.math.BigDecimal;
import java.time.Duration;
import java.nio.charset.StandardCharsets;
import java.time.LocalDate;
import java.util.ArrayList;
import java.util.List;
import java.util.UUID;
import java.util.concurrent.TimeUnit;
import org.apache.kafka.clients.consumer.Consumer;
import org.apache.kafka.clients.consumer.ConsumerRecord;
import org.apache.kafka.common.header.Header;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.context.annotation.Import;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.kafka.core.ConsumerFactory;
import org.springframework.kafka.core.KafkaTemplate;
import org.springframework.kafka.test.utils.KafkaTestUtils;

/**
 * The whole consumer against a real Kafka and a real PostgreSQL (Testcontainers): events are put on
 * meter-readings-stored with a KafkaTemplate, the way Debezium puts them there, and the listener's three threads
 * pick them up on their own. Nothing is called directly, so the tests wait with Awaitility (check every 100 ms, for at
 * most 30 s) instead of sleeping.
 *
 * <p>The redelivery test is how a crash between the database commit and the offset commit looks from the consumer's
 * side: the same event arrives a second time. A real crash at that exact moment cannot be produced reliably in a test;
 * its effect can, and the effect is what the processed_event table exists for.
 */
@SpringBootTest
@Import(TestcontainersConfiguration.class)
class ReadingsStoredListenerTest {

    private static final LocalDate DAY = LocalDate.of(2026, 11, 25);

    @Autowired KafkaTemplate<String, String> kafka;     // Spring Boot's producer; key and value as text by default
    @Autowired JdbcClient jdbc;
    @Autowired ConsumerFactory<String, String> consumers;   // Spring Boot's, from spring.kafka.consumer.* (Stage 5)

    private void send(String meter, String json) throws Exception {
        kafka.send(Topics.READINGS_STORED, meter, json).get(10, TimeUnit.SECONDS);   // key = meter, as the router sets it
    }

    private BigDecimal totalOrZero(String meter, LocalDate day) {
        return jdbc.sql("SELECT coalesce(sum(total_kwh), 0) FROM meter_daily_usage WHERE meter_id = :m AND usage_date = :d")
                .param("m", meter).param("d", day).query(BigDecimal.class).single();
    }

    private int alerts(String meter) {
        return jdbc.sql("SELECT count(*) FROM outbox WHERE aggregateid = :m").param("m", meter).query(Integer.class).single();
    }

    @Test
    void an_event_on_the_topic_reaches_the_daily_total() throws Exception {
        String meter = TestEvents.newMeter("MTR-L-");
        send(meter, TestEvents.readingsStored(meter, "2026-11-25T00:00:00Z", "1.5", "2026-11-25T00:15:00Z", "3.0"));
        await().atMost(Duration.ofSeconds(30)).pollInterval(Duration.ofMillis(100))
                .untilAsserted(() -> assertThat(totalOrZero(meter, DAY)).isEqualByComparingTo("4.5"));
        assertThat(alerts(meter)).isZero();
    }

    @Test
    void the_same_event_delivered_twice_is_counted_once_and_alerts_once() throws Exception {
        String meter = TestEvents.newMeter("MTR-L-");
        String crossing = TestEvents.readingsStoredWithId(UUID.randomUUID().toString(), meter, "2026-11-25T00:00:00Z", "12.0");
        send(meter, crossing);                                                 // the first delivery
        send(meter, crossing);                                                 // the redelivery: same event_id
        // A third event with the same key, for a different day. The same key means the same partition, read in order,
        // so once this one has been applied, the repeat before it has certainly been read (and skipped) too.
        send(meter, TestEvents.readingsStored(meter, "2026-11-20T00:00:00Z", "0.5"));
        await().atMost(Duration.ofSeconds(30)).pollInterval(Duration.ofMillis(100))
                .untilAsserted(() -> assertThat(totalOrZero(meter, DAY.minusDays(5))).isEqualByComparingTo("0.5"));
        assertThat(totalOrZero(meter, DAY)).isEqualByComparingTo("12.0");     // not 24.0
        assertThat(alerts(meter)).isEqualTo(1);                                // not 2
    }

    /**
     * Stage 5: a poison event (not JSON) is not retried, goes to meter-readings-stored.DLT with Spring's headers, and
     * does not block the partition: the next event with the same key, behind it in the same partition, is counted.
     */
    @Test
    void a_poison_event_goes_to_the_dead_letter_topic_and_the_next_one_is_still_counted() throws Exception {
        String meter = TestEvents.newMeter("MTR-L-");
        String marker = UUID.randomUUID().toString();
        send(meter, "not json " + marker);
        send(meter, TestEvents.readingsStored(meter, "2026-11-25T00:00:00Z", "2.5"));
        await().atMost(Duration.ofSeconds(30)).pollInterval(Duration.ofMillis(100))
                .untilAsserted(() -> assertThat(totalOrZero(meter, DAY)).isEqualByComparingTo("2.5"));

        List<ConsumerRecord<String, String>> dead = new ArrayList<>();
        try (Consumer<String, String> reader = consumers.createConsumer("dlt-reader-" + marker, null)) {
            reader.subscribe(List.of(Topics.READINGS_STORED + ".DLT"));
            await().atMost(Duration.ofSeconds(30)).until(() -> {
                KafkaTestUtils.getRecords(reader, Duration.ofSeconds(1)).forEach(r -> {
                    if (r.value() != null && r.value().contains(marker)) {
                        dead.add(r);
                    }
                });
                return !dead.isEmpty();
            });
        }
        ConsumerRecord<String, String> record = dead.get(0);
        assertThat(record.key()).isEqualTo(meter);
        assertThat(text(record, "kafka_dlt-original-topic")).isEqualTo(Topics.READINGS_STORED);
        assertThat(text(record, "kafka_dlt-original-consumer-group")).isEqualTo("usage-service");
        assertThat(text(record, "kafka_dlt-exception-cause-fqcn")).startsWith("tools.jackson.");   // Jackson 3's parse error
        // For the pre-check's log: every header Spring wrote, as the lesson shows them.
        for (Header h : record.headers()) {
            String v = new String(h.value(), StandardCharsets.UTF_8);
            System.out.println("DLT header " + h.key() + " = " + v.substring(0, Math.min(120, v.length())).replace('\n', ' '));
        }
    }

    private static String text(ConsumerRecord<String, String> record, String header) {
        Header h = record.headers().lastHeader(header);
        return h == null ? null : new String(h.value(), StandardCharsets.UTF_8);
    }
}

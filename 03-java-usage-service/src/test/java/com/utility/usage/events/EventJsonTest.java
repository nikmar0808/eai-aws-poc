package com.utility.usage.events;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import java.math.BigDecimal;
import java.nio.file.Files;
import java.nio.file.Path;
import java.time.Instant;
import java.time.LocalDate;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import org.junit.jupiter.api.Test;
import tools.jackson.databind.json.JsonMapper;

/**
 * Contract tests on both sides of usage-service, without Spring.
 *
 * <ul>
 *   <li>As a consumer: the producer's own example events, docs/api/events/examples/readings-stored/valid-*.json,
 *       must be readable. If the producer's contract changes in a way this reader cannot follow, this fails here.</li>
 *   <li>As a producer: the event it builds must have exactly the fields its schema lists, the required ones included,
 *       in the formats the schema asks for. The schema file is read from docs/api/events, the same file CI checks.</li>
 * </ul>
 * Maven runs tests from the module's folder, 03-java-usage-service, so the shared contracts are at ../docs/api.
 */
class EventJsonTest {

    private static final Path EVENTS = Path.of("..", "docs", "api", "events");
    private final JsonMapper mapper = JsonMapper.builder().build();            // the same defaults Spring Boot uses
    private final EventJson json = new EventJson(mapper);

    @Test
    void every_valid_readings_stored_example_of_the_producer_can_be_read() throws Exception {
        List<Path> examples;
        try (var files = Files.list(EVENTS.resolve("examples/readings-stored"))) {
            examples = files.filter(p -> p.getFileName().toString().startsWith("valid-")).sorted().toList();
        }
        assertThat(examples).isNotEmpty();
        for (Path example : examples) {
            ReadingsStored event = json.readReadingsStored(Files.readString(example));
            assertThat(event.meterId()).as(example.toString()).isNotBlank();
            assertThat(event.readings()).as(example.toString()).isNotEmpty();
            assertThat(event.readings()).allSatisfy(r -> assertThat(r.kwhValue()).isPositive());
        }
    }

    @Test
    void a_field_the_producer_adds_later_is_ignored() {
        String withExtra = "{\"event_id\":\"" + UUID.randomUUID() + "\",\"occurred_at\":\"2026-11-25T04:30:12Z\","
                + "\"meter_id\":\"MTR-0001\",\"grid_zone\":\"SOUTH-01\",\"new_field\":42,"
                + "\"readings\":[{\"timestamp\":\"2026-11-25T00:00:00Z\",\"kwh_value\":1.5,\"voltage\":null}]}";
        assertThat(json.readReadingsStored(withExtra).readings()).hasSize(1);      // the tolerant reader
    }

    @Test
    void malformed_or_unusable_events_are_refused_before_anything_is_written() {
        assertThatThrownBy(() -> json.readReadingsStored("not json")).isInstanceOf(RuntimeException.class);
        assertThatThrownBy(() -> json.readReadingsStored("{\"meter_id\":\"MTR-0001\",\"readings\":[]}"))
                .isInstanceOf(IllegalArgumentException.class);
        assertThatThrownBy(() -> json.readReadingsStored("{\"event_id\":\"not-a-uuid\",\"meter_id\":\"MTR-0001\","
                + "\"readings\":[{\"timestamp\":\"2026-11-25T00:00:00Z\",\"kwh_value\":1.0}]}"))
                .isInstanceOf(IllegalArgumentException.class);
    }

    @Test
    void the_event_it_builds_has_exactly_the_fields_of_its_schema() throws Exception {
        @SuppressWarnings("unchecked")
        Map<String, Object> schema = mapper.readValue(
                Files.readString(EVENTS.resolve("usage-threshold-exceeded.schema.json")), Map.class);
        @SuppressWarnings("unchecked")
        Map<String, Object> properties = (Map<String, Object>) schema.get("properties");
        @SuppressWarnings("unchecked")
        List<String> required = (List<String>) schema.get("required");

        String event = json.usageThresholdExceeded(UUID.randomUUID(), Instant.parse("2026-11-25T09:12:00.123456789Z"),
                "MTR-0001", LocalDate.of(2026, 11, 25), new BigDecimal("10.000000"), new BigDecimal("10.400000"),
                UUID.randomUUID().toString());

        List<String> fields = json.propertyNames(event);
        assertThat(fields).containsExactlyInAnyOrderElementsOf(properties.keySet());  // nothing missing, nothing extra
        assertThat(fields).containsAll(required);
    }

    @Test
    void the_event_it_builds_uses_the_contract_formats() {
        UUID id = UUID.randomUUID();
        String event = json.usageThresholdExceeded(id, Instant.parse("2026-11-25T09:12:00.123456789Z"),
                "MTR-0001", LocalDate.of(2026, 11, 25), new BigDecimal("10.000000"), new BigDecimal("10.400000"),
                "6f1c2d4e-8a7b-4c3d-9e1f-2a3b4c5d6e7f");
        assertThat(event)
                .contains("\"event_id\":\"" + id + "\"")
                .contains("\"occurred_at\":\"2026-11-25T09:12:00.123456Z\"")   // UTC, Z, microseconds like the producer
                .contains("\"usage_date\":\"2026-11-25\"")                      // a date, no time
                .contains("\"threshold_kwh\":10.0")                              // numbers, not strings, no trailing zeros
                .contains("\"total_kwh\":10.4")
                .contains("\"caused_by_event_id\":\"6f1c2d4e-8a7b-4c3d-9e1f-2a3b4c5d6e7f\"");
    }

    @Test
    void totals_are_written_the_way_people_write_them() {
        assertThat(EventJson.plain(new BigDecimal("10.000000"))).hasToString("10.0");
        assertThat(EventJson.plain(new BigDecimal("10.400000"))).hasToString("10.4");
        assertThat(EventJson.plain(new BigDecimal("0.125000"))).hasToString("0.125");
    }
}

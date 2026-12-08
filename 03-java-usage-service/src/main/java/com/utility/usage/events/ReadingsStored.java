package com.utility.usage.events;

import com.fasterxml.jackson.annotation.JsonIgnoreProperties;
import com.fasterxml.jackson.annotation.JsonProperty;
import java.math.BigDecimal;
import java.util.List;

/**
 * The ReadingsStored event, as this consumer reads it (docs/api/events/readings-stored.schema.json is the contract).
 *
 * <p>A record with one component per field the consumer needs. {@code @JsonProperty} maps the contract's snake_case
 * names to Java's camelCase. {@code @JsonIgnoreProperties(ignoreUnknown = true)} makes it a <em>tolerant reader</em>:
 * a field the producer adds later (a BACKWARD-compatible change the registry allows) is skipped, not an error.
 * Times are kept as the contract's text and parsed where they are used, so the parsing rules are in one place.
 *
 * <p>Jackson 3 (Spring Boot 4) keeps its annotations in the old package {@code com.fasterxml.jackson.annotation};
 * only the rest of Jackson moved to {@code tools.jackson}.
 */
@JsonIgnoreProperties(ignoreUnknown = true)
public record ReadingsStored(
        @JsonProperty("event_id") String eventId,          // the idempotency key of this consumer
        @JsonProperty("occurred_at") String occurredAt,    // when python-validator stored the batch, UTC
        @JsonProperty("meter_id") String meterId,          // also the Kafka key
        @JsonProperty("grid_zone") String gridZone,        // not used for totals; kept for completeness
        @JsonProperty("readings") List<Reading> readings) {

    /**
     * One stored reading. kWh as BigDecimal: Jackson reads the JSON number's exact digits, so 0.1 stays 0.1
     * (a double would hold 0.1000000000000000055...).
     */
    @JsonIgnoreProperties(ignoreUnknown = true)
    public record Reading(
            @JsonProperty("timestamp") String timestamp,   // e.g. 2026-11-25T18:30:00Z
            @JsonProperty("kwh_value") BigDecimal kwhValue,
            @JsonProperty("voltage") Double voltage) {      // null when the meter sent none; not used here
    }
}
